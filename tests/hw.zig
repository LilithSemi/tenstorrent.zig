const std = @import("std");
const tt = @import("tenstorrent");

const tile = tt.blackhole.tensix_tiles[0];
/// `NOC_ID_LOGICAL`, the coordinates of the tile in the low 12 bits.
const noc_id_logical = 0xFFB2_0148;

test "tile memory returns the bytes written" {
    var device = try tt.Device.open(0);
    defer device.close();
    try device.claim();
    try std.testing.expect(device.isP150a());
    try device.powerOn();

    // A window with a wrong target must not get a write.
    var id: [4]u8 = undefined;
    try device.read(tile, noc_id_logical, &id);
    const coordinates = std.mem.readInt(u32, &id, .little) & 0xFFF;
    try std.testing.expectEqual(@as(u32, tile.y) << 6 | tile.x, coordinates);

    var data: [4099]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i *% 31);
    try device.write(tile, tt.layout.data + 1, &data);
    var out: [data.len]u8 = undefined;
    try device.read(tile, tt.layout.data + 1, &out);
    try std.testing.expectEqualSlices(u8, &data, &out);
}

// Reads the word at 0x29000, adds 1, writes it to 0x29004, then writes the done word.
const add_one = [_]u32{
    0x0002_92B7, // lui  t0, 0x29
    0x0002_A303, // lw   t1, 0(t0)
    0x0013_0313, // addi t1, t1, 1
    0x0062_A223, // sw   t1, 4(t0)
    0x0FF0_000F, // fence
    0x0002_A2B7, // lui  t0, 0x2a
    0x0010_0313, // li   t1, 1
    0x0062_A023, // sw   t1, 0(t0)
    0x0000_006F, // j    .
};

test "one core runs a program two times with new arguments" {
    var device = try tt.Device.open(0);
    defer device.close();
    try device.claim();
    try std.testing.expect(device.isP150a());
    try device.powerOn();

    // A window with a wrong target must not get a write.
    var id: [4]u8 = undefined;
    try device.read(tile, noc_id_logical, &id);
    const coordinates = std.mem.readInt(u32, &id, .little) & 0xFFF;
    try std.testing.expectEqual(@as(u32, tile.y) << 6 | tile.x, coordinates);
    try device.holdCoresOnClose(tile);

    const program: tt.Program = .{
        .brisc = .{
            .entry = tt.layout.brisc_code,
            .segments = &.{.{ .address = tt.layout.brisc_code, .bytes = std.mem.sliceAsBytes(&add_one) }},
        },
        .args_address = tt.layout.args,
        .args_size_max = 8,
        .done_address = tt.layout.done,
    };
    const tiles = [_]tt.blackhole.Coord{tile};
    var launcher = try tt.launcher.Launcher(tt.Device).load(&device, &tiles, &program);
    defer launcher.stop() catch {};

    for ([_]u32{ 41, 1000 }) |input| {
        try launcher.start(&.{std.mem.asBytes(&input)});
        try launcher.wait(std.testing.io, .fromMilliseconds(100));
        var out: [4]u8 = undefined;
        try device.read(tile, tt.layout.args + 4, &out);
        try std.testing.expectEqual(input + 1, std.mem.readInt(u32, &out, .little));
    }
}

test "card memory returns the bytes written in each bank" {
    var device = try tt.Device.open(0);
    defer device.close();
    try device.claim();
    try std.testing.expect(device.isP150a());
    try device.powerOn();
    var allocator = try tt.memory.Allocator.init(std.testing.allocator);
    defer allocator.deinit();

    for (0..tt.blackhole.dram_bank_count) |i| {
        const block = try allocator.alloc(3 * 1024 * 1024);
        var data: [257]u8 = undefined;
        @memset(&data, @truncate(i + 1));
        // The offset crosses a window boundary.
        try tt.memory.write(&device, block, 2 * 1024 * 1024 - 100, &data);
        var out: [data.len]u8 = undefined;
        try tt.memory.read(&device, block, 2 * 1024 * 1024 - 100, &out);
        try std.testing.expectEqualSlices(u8, &data, &out);
    }
}

test "a tile reads and writes host memory" {
    var device = try tt.Device.open(0);
    defer device.close();
    try device.claim();
    try std.testing.expect(device.isP150a());
    try device.powerOn();

    // A window with a wrong target must not get a write.
    var id: [4]u8 = undefined;
    try device.read(tile, noc_id_logical, &id);
    const coordinates = std.mem.readInt(u32, &id, .little) & 0xFFF;
    try std.testing.expectEqual(@as(u32, tile.y) << 6 | tile.x, coordinates);
    try device.holdCoresOnClose(tile);

    const out_offset = 4096;
    const flag_offset = 8192;
    const host = try device.allocHost(3 * 4096);
    defer device.freeHost(host) catch {};

    const elf = @embedFile("host_copy");
    var segments: [tt.Program.max_segments]tt.Program.Segment = undefined;
    const program: tt.Program = .{
        .brisc = try tt.elf.image(elf, &segments),
        .args_address = tt.layout.args,
        .args_size_max = 36,
        .done_address = tt.layout.done,
    };
    const tiles = [_]tt.blackhole.Coord{tile};
    var launcher = try tt.launcher.Launcher(tt.Device).load(&device, &tiles, &program);
    // This runs before `freeHost`, so no core uses the buffer after it.
    defer launcher.stop() catch {};

    const len = 1536;
    const input = host.bytes[0..len];
    const output = host.bytes[out_offset..][0..len];
    const flag: *u32 = @ptrCast(@alignCast(host.bytes.ptr + flag_offset));
    const pcie = @as(u32, tt.blackhole.pcie_tile.y) << 6 | tt.blackhole.pcie_tile.x;
    const io = std.testing.io;

    var total_ns: i96 = 0;
    const rounds = 500;
    for (1..rounds + 1) |round| {
        for (input, 0..) |*b, i| b.* = @truncate(round *% 131 +% i *% 7);
        @memset(output, 0);
        const source = host.noc_address;
        const destination = source + out_offset;
        const flag_address = source + flag_offset;
        const args = [_]u32{
            @truncate(source),
            @truncate(source >> 32),
            len,
            @intCast(round),
            @truncate(destination),
            @truncate(destination >> 32),
            @truncate(flag_address),
            @truncate(flag_address >> 32),
            pcie,
        };

        const start = std.Io.Clock.awake.now(io);
        try launcher.start(&.{std.mem.sliceAsBytes(&args)});
        // The wait does not read the card.
        while (@atomicLoad(u32, flag, .acquire) != round) {
            if (start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds() > 100 * std.time.ns_per_ms) {
                return error.NoFlag;
            }
            std.atomic.spinLoopHint();
        }
        total_ns += start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
        // The data must be here when the flag is here.
        try std.testing.expectEqualSlices(u8, input, output);
        try launcher.wait(io, .fromMilliseconds(100));
    }
    std.debug.print("host round trip: {d} us from start to flag\n", .{@divTrunc(total_ns, rounds * std.time.ns_per_us)});
}

/// Arguments of `host_copy`.
fn copyArgs(source: u64, destination: u64, flag: u64, len: u32, value: u32) [9]u32 {
    const pcie = @as(u32, tt.blackhole.pcie_tile.y) << 6 | tt.blackhole.pcie_tile.x;
    return .{
        @truncate(source),      @truncate(source >> 32),
        len,                    value,
        @truncate(destination), @truncate(destination >> 32),
        @truncate(flag),        @truncate(flag >> 32),
        pcie,
    };
}

fn waitFlag(flag: *const u32, value: u32) !void {
    const io = std.testing.io;
    const start = std.Io.Clock.awake.now(io);
    while (@atomicLoad(u32, flag, .acquire) != value) {
        if (start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds() > 100 * std.time.ns_per_ms) {
            return error.NoFlag;
        }
        std.atomic.spinLoopHint();
    }
}

/// The cards of a QuietBox.
const card_count = 4;

test "all cards use one host buffer" {
    // The defers run in reverse order: stop the cores, unpin, close.
    var devices: [card_count]tt.Device = undefined;
    var opened: usize = 0;
    defer for (devices[0..opened]) |*device| device.close();
    for (&devices, 0..) |*device, card| {
        device.* = try tt.Device.open(@intCast(card));
        opened += 1;
        try device.claim();
        try std.testing.expect(device.isP150a());
        try device.powerOn();
        // A window with a wrong target must not get a write.
        var id: [4]u8 = undefined;
        try device.read(tile, noc_id_logical, &id);
        const coordinates = std.mem.readInt(u32, &id, .little) & 0xFFF;
        try std.testing.expectEqual(@as(u32, tile.y) << 6 | tile.x, coordinates);
        try device.holdCoresOnClose(tile);
    }

    // Pages: input, one result for each card, one copy for each card, flags.
    const page = 4096;
    const flag_page = 1 + 2 * card_count;
    const host = try devices[0].allocHost((flag_page + 1) * page);
    defer devices[0].freeHost(host) catch {};

    var buffers: [card_count]tt.Device.HostBuffer = undefined;
    buffers[0] = host;
    var mapped: usize = 1;
    defer for (devices[1..mapped], buffers[1..mapped]) |*device, buffer| device.unmapHost(buffer) catch {};
    for (devices[1..], buffers[1..]) |*device, *buffer| {
        buffer.* = try device.mapHost(host.bytes);
        mapped += 1;
    }

    var segments: [tt.Program.max_segments]tt.Program.Segment = undefined;
    const program: tt.Program = .{
        .brisc = try tt.elf.image(@embedFile("host_copy"), &segments),
        .args_address = tt.layout.args,
        .args_size_max = 36,
        .done_address = tt.layout.done,
    };
    const tiles = [_]tt.blackhole.Coord{tile};
    const Launcher = tt.launcher.Launcher(tt.Device);
    var launchers: [card_count]Launcher = undefined;
    var loaded: usize = 0;
    defer for (launchers[0..loaded]) |*launcher| launcher.stop() catch {};
    for (&launchers, &devices) |*launcher, *device| {
        launcher.* = try Launcher.load(device, &tiles, &program);
        loaded += 1;
    }

    const len = 1536;
    const input = host.bytes[0..len];
    const io = std.testing.io;

    for (1..200 + 1) |round| {
        const value: u32 = @intCast(round);
        for (input, 0..) |*b, i| b.* = @truncate(round *% 131 +% i *% 7);
        @memset(host.bytes[page .. flag_page * page], 0);

        // All cards read the input at the same time.
        for (&launchers, buffers, 0..) |*launcher, buffer, i| {
            const args = copyArgs(
                buffer.noc_address,
                buffer.noc_address + (1 + i) * page,
                buffer.noc_address + flag_page * page + i * 64,
                len,
                value,
            );
            try launcher.start(&.{std.mem.sliceAsBytes(&args)});
        }
        for (&launchers, 0..) |*launcher, i| {
            try waitFlag(@ptrCast(@alignCast(&host.bytes[flag_page * page + i * 64])), value);
            try std.testing.expectEqualSlices(u8, input, host.bytes[(1 + i) * page ..][0..len]);
            try launcher.wait(io, .fromMilliseconds(100));
        }

        // Each card reads what the card before it wrote.
        for (&launchers, buffers, 0..) |*launcher, buffer, i| {
            const before = (i + card_count - 1) % card_count;
            const flag_offset = flag_page * page + (card_count + i) * 64;
            const args = copyArgs(
                buffer.noc_address + (1 + before) * page,
                buffer.noc_address + (1 + card_count + i) * page,
                buffer.noc_address + flag_offset,
                len,
                value,
            );
            try launcher.start(&.{std.mem.sliceAsBytes(&args)});
            try waitFlag(@ptrCast(@alignCast(&host.bytes[flag_offset])), value);
            try std.testing.expectEqualSlices(u8, input, host.bytes[(1 + card_count + i) * page ..][0..len]);
            try launcher.wait(io, .fromMilliseconds(100));
        }
    }
}

test "one write reaches all tiles" {
    var device = try tt.Device.open(3);
    defer device.close();
    try device.claim();
    try std.testing.expect(device.isP150a());
    try std.testing.expectError(error.NotPowered, device.writeAll(tt.layout.data, "abcd", .ordered));
    try device.powerOn();
    try std.testing.expectError(error.Unaligned, device.writeAll(tt.layout.data + 2, "abcd", .ordered));
    try std.testing.expectError(error.OutOfBounds, device.writeAll(tt.blackhole.l1_size - 4, "abcdefgh", .ordered));

    const gpa = std.testing.allocator;
    const address = tt.layout.data + 4;
    const len = 98 * 1024 + 4;
    const words = try gpa.alloc(u32, len / 4);
    defer gpa.free(words);
    const out = try gpa.alloc(u8, len);
    defer gpa.free(out);

    for (tt.blackhole.tensix_tiles) |t| {
        try device.write(t, address - 4, "head");
        try device.write(t, address + len, "tail");
    }

    const io = std.testing.io;
    const rounds = 20;
    for ([_]tt.Device.Order{ .ordered, .posted }) |order| {
        var total_ns: i96 = 0;
        for (1..rounds + 1) |round| {
            for (words, 0..) |*word, i| word.* = @as(u32, @truncate(i +% round *% len +% @backingInt(order))) *% 0x9E37_79B1;
            const start = std.Io.Clock.awake.now(io);
            try device.writeAll(address, std.mem.sliceAsBytes(words), order);
            total_ns += start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
        }
        // A posted write can still be on its way.
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        for (tt.blackhole.tensix_tiles) |t| {
            try device.read(t, address, out);
            try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(words), out);
        }
        const ns: f64 = @floatFromInt(total_ns);
        std.debug.print("\n{t} write to all tiles: {d} bytes in {d:.1} us, {d:.0} MB/s for each tile", .{
            order,
            len,
            ns / rounds / 1e3,
            @as(f64, len) * rounds * 1e3 / ns,
        });
    }
    // A small write after the data, as for a start word.
    try device.writeAll(address + len + 4, "go!!", .ordered);

    for (tt.blackhole.tensix_tiles) |t| {
        var edge: [4]u8 = undefined;
        try device.read(t, address - 4, &edge);
        try std.testing.expectEqualStrings("head", &edge);
        try device.read(t, address + len, &edge);
        try std.testing.expectEqualStrings("tail", &edge);
        try device.read(t, address + len + 4, &edge);
        try std.testing.expectEqualStrings("go!!", &edge);
    }

    // A write to one tile that is in the tile when the call returns.
    const small = std.mem.sliceAsBytes(words)[0..2048];
    for (tt.blackhole.tensix_tiles[0..4]) |t| {
        try device.writeBulk(t, address, small);
        try device.read(t, address, out[0..small.len]);
        try std.testing.expectEqualSlices(u8, small, out[0..small.len]);
    }
}

test "all compute tiles run a program two times" {
    var device = try tt.Device.open(0);
    defer device.close();
    try std.testing.expect(device.isP150a());
    try device.claim();
    try device.powerOn();

    const tiles = &tt.blackhole.tensix_tiles;
    for (tiles) |t| try device.holdCoresOnClose(t);
    var launcher = try tt.launcher.Launcher(tt.Device).load(&device, tiles, &addOneProgram());
    defer launcher.stop() catch {};

    var inputs: [tiles.len]u32 = undefined;
    var args: [tiles.len][]const u8 = undefined;
    for ([_]u32{ 100, 9000 }) |base| {
        for (&inputs, &args, 0..) |*input, *arg, i| {
            input.* = base + @as(u32, @intCast(i));
            arg.* = std.mem.asBytes(input);
        }
        try launcher.start(&args);
        try launcher.wait(std.testing.io, .fromMilliseconds(500));
        for (tiles, inputs) |t, input| {
            var out: [4]u8 = undefined;
            try device.read(t, tt.layout.args + 4, &out);
            try std.testing.expectEqual(input + 1, std.mem.readInt(u32, &out, .little));
        }
    }
}

test "tiles of a program that dies are held in reset" {
    const tiles = [_]tt.blackhole.Coord{
        tt.blackhole.tensix_tiles[0],
        tt.blackhole.tensix_tiles[1],
        tt.blackhole.tensix_tiles[tt.blackhole.tensix_tiles.len - 1],
    };
    // This file keeps the card on. With the last vote gone, the cores stop for that
    // reason alone, and the test cannot fail.
    var holder = try tt.Device.open(0);
    defer holder.close();
    try holder.powerOn();
    try runAndDie(struct {
        fn run(held: []const tt.blackhole.Coord) !void {
            var device = try tt.Device.open(0);
            try device.claim();
            try device.powerOn();
            var launcher = try tt.launcher.Launcher(tt.Device).load(&device, held, &addOneProgram());
            for (held) |t| try device.holdCoresOnClose(t);
            try launcher.start(&.{});
        }
    }.run, &tiles);

    for (tiles) |t| {
        const value = try softReset(&holder, t);
        try std.testing.expectEqual(tt.blackhole.core_reset_mask, value & tt.blackhole.core_reset_mask);
    }
}

const eth_tile: tt.blackhole.Coord = .{ .x = 24, .y = 25 };

test "a program that dies during an ethernet send leaves the second core in reset" {
    try runAndDie(struct {
        fn run(_: []const tt.blackhole.Coord) !void {
            var near = try tt.Device.open(0);
            var far = try tt.Device.open(2);
            try near.claim();
            try far.claim();
            var segments: [tt.Program.max_segments]tt.Program.Segment = undefined;
            try tt.ethernet.load(&near, eth_tile, try tt.elf.image(@embedFile("eth_send"), &segments));
            try near.holdEthernetOnClose(eth_tile);
            try near.write(eth_tile, 0x10100, &@as([4]u8, @splat(0)));
            // About one second of sends.
            const args = [_]u32{ 0x20000, 0x10200, 256 * 1024, 1, 200_000 };
            try near.write(eth_tile, 0x10000, std.mem.sliceAsBytes(&args));
            try tt.ethernet.start(&near, eth_tile);
            try std.Io.sleep(std.testing.io, .fromMilliseconds(50), .awake);
        }
    }.run, &.{});

    var near = try tt.Device.open(0);
    defer near.close();
    try std.testing.expect(try softReset(&near, eth_tile) & tt.blackhole.eth_core1_reset != 0);
    // The send was not complete when the program died.
    var done: [4]u8 = undefined;
    try near.read(eth_tile, 0x10100, &done);
    try std.testing.expectEqual(0, std.mem.readInt(u32, &done, .little));
    try std.testing.expect((try tt.ethernet.link(&near, eth_tile)) != null);
}

const add_one_segments = [_]tt.Program.Segment{.{ .address = tt.layout.brisc_code, .bytes = std.mem.sliceAsBytes(&add_one) }};

fn addOneProgram() tt.Program {
    return .{
        .brisc = .{
            .entry = tt.layout.brisc_code,
            .segments = &add_one_segments,
        },
        .args_address = tt.layout.args,
        .args_size_max = 8,
        .done_address = tt.layout.done,
    };
}

fn softReset(device: *tt.Device, t: tt.blackhole.Coord) !u32 {
    var bytes: [4]u8 = undefined;
    try device.read(t, tt.blackhole.reg.soft_reset, &bytes);
    const value = std.mem.readInt(u32, &bytes, .little);
    if (value == 0xFFFF_FFFF) return error.CardLost;
    return value;
}

/// Runs `run` in a new process that then kills itself, so nothing is closed or
/// stopped by the program.
fn runAndDie(run: fn ([]const tt.blackhole.Coord) anyerror!void, tiles: []const tt.blackhole.Coord) !void {
    const linux = std.os.linux;
    const pid = linux.fork();
    if (linux.errno(pid) != .SUCCESS) return error.ForkFailed;
    if (pid == 0) {
        run(tiles) catch |err| {
            std.debug.print("child failed: {t}\n", .{err});
            linux.exit_group(1);
        };
        _ = linux.kill(linux.getpid(), .KILL);
        linux.exit_group(2);
    }
    var status: i32 = 0;
    const waited = linux.waitpid(@intCast(pid), &status, 0);
    if (linux.errno(waited) != .SUCCESS) return error.WaitFailed;
    // Signal 9 and no exit code.
    try std.testing.expectEqual(9, status);
}

test "every ethernet link names the tile at its other end" {
    var devices: [card_count]tt.Device = undefined;
    var open: usize = 0;
    defer for (devices[0..open]) |*device| device.close();
    for (&devices, 0..) |*device, card| {
        device.* = try tt.Device.open(@intCast(card));
        open += 1;
        try device.claim();
    }

    var found: usize = 0;
    for (&devices) |*device| for (tt.blackhole.eth_tiles) |eth| {
        const near = (try tt.ethernet.link(device, eth)) orelse continue;
        found += 1;
        // Exactly one card has that tile with a link back to this one.
        var ends: usize = 0;
        for (&devices) |*other| {
            const far = (try tt.ethernet.link(other, near.remote_tile)) orelse continue;
            if (far.board != near.remote_board) continue;
            try std.testing.expectEqual(near.board, far.remote_board);
            try std.testing.expectEqual(eth, far.remote_tile);
            ends += 1;
        }
        try std.testing.expectEqual(1, ends);
    };
    // Four cards in a ring with four links between neighbors.
    try std.testing.expectEqual(32, found);
}

test "the second core of an ethernet tile sends to another card" {
    var near = try tt.Device.open(0);
    defer near.close();
    var far = try tt.Device.open(2);
    defer far.close();
    try std.testing.expect(near.isP150a() and far.isP150a());
    try near.claim();
    try far.claim();

    const eth: tt.blackhole.Coord = .{ .x = 24, .y = 25 };
    const link = (try tt.ethernet.link(&near, eth)) orelse return error.NoLink;
    const other = (try tt.ethernet.link(&far, link.remote_tile)) orelse return error.NoLink;
    // The far end must be the card that the test reads.
    try std.testing.expectEqual(link.remote_board, other.board);
    try std.testing.expectEqual(link.board, other.remote_board);
    try std.testing.expectEqual(eth, other.remote_tile);

    const args_address = 0x10000;
    const done_address = 0x10100;
    const flag_address = 0x10200;
    const data_address = 0x20000;

    var segments: [tt.Program.max_segments]tt.Program.Segment = undefined;
    const image = try tt.elf.image(@embedFile("eth_send"), &segments);
    try tt.ethernet.load(&near, eth, image);
    try near.holdEthernetOnClose(eth);
    defer tt.ethernet.stop(&near, eth) catch {};

    const gpa = std.testing.allocator;
    const max_len = 256 * 1024;
    const data = try gpa.alloc(u8, max_len);
    defer gpa.free(data);
    const out = try gpa.alloc(u8, max_len);
    defer gpa.free(out);
    const io = std.testing.io;

    const Case = struct { len: u32, times: u32 = 1 };
    const cases = [_]Case{ .{ .len = 16 }, .{ .len = 1024 }, .{ .len = 16 * 1024 }, .{ .len = max_len }, .{ .len = max_len, .times = 4000 } };
    for (cases, 1..) |case, round| {
        const len = case.len;
        const value: u32 = @intCast(0x1000 + round);
        for (data[0..len], 0..) |*b, i| b.* = @truncate(round *% 131 +% i *% 7 +% i / 256);
        try tt.ethernet.stop(&near, eth);
        try near.write(eth, data_address, data[0..len]);
        @memset(out[0..len], 0);
        try far.write(link.remote_tile, data_address, out[0..len]);
        try far.write(link.remote_tile, flag_address, &@as([16]u8, @splat(0)));
        // A write returns before it lands. Without this read, the zeros can land
        // on top of the data from the link.
        var cleared: [4]u8 = undefined;
        try far.read(link.remote_tile, flag_address, &cleared);
        try near.write(eth, flag_address, &@as([16]u8, @splat(0)));
        try near.write(eth, done_address, &@as([4]u8, @splat(0)));
        const args = [_]u32{ data_address, flag_address, len, value, case.times };
        try near.write(eth, args_address, std.mem.sliceAsBytes(&args));

        const start = std.Io.Clock.awake.now(io);
        try tt.ethernet.start(&near, eth);
        var word: [4]u8 = undefined;
        while (true) {
            try far.read(link.remote_tile, flag_address, &word);
            if (std.mem.readInt(u32, &word, .little) == value) break;
            if (std.mem.readInt(u32, &word, .little) == 0xFFFF_FFFF) return error.CardLost;
            if (start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds() > 200 * std.time.ns_per_ms) {
                try near.read(eth, done_address, &word);
                std.debug.print("no flag, sender done word {any}\n", .{word});
                return error.NoFlag;
            }
            try std.Io.sleep(io, .fromMicroseconds(5), .awake);
        }
        const ns = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
        // The end of the data can land after the flag.
        for (tt.relay.pending_writes) |counter| {
            while (true) {
                try far.read(link.remote_tile, counter, &word);
                if (std.mem.readInt(u32, &word, .little) == 0) break;
            }
        }
        try far.read(link.remote_tile, data_address, out[0..len]);
        try std.testing.expectEqualSlices(u8, data[0..len], out[0..len]);
        const sent = @as(u64, len) * case.times;
        std.debug.print("\neth send: {d} bytes in {d} us, {d} MB/s", .{ sent, @divTrunc(ns, std.time.ns_per_us), @divTrunc(sent * 1000, @as(u64, @intCast(ns))) });
    }

    // The link core must still run.
    try std.testing.expect((try tt.ethernet.link(&near, eth)) != null);
}

test "a tile sends to a tile of another card through the ethernet relay" {
    var near = try tt.Device.open(0);
    defer near.close();
    var far = try tt.Device.open(2);
    defer far.close();
    try near.claim();
    try far.claim();
    try near.powerOn();
    try far.powerOn();
    try near.holdCoresOnClose(tile);
    try far.holdCoresOnClose(tile);

    const near_eth = eth_tile;
    const link = (try tt.ethernet.link(&near, near_eth)) orelse return error.NoLink;
    const far_eth = link.remote_tile;
    const other = (try tt.ethernet.link(&far, far_eth)) orelse return error.NoLink;
    // The far end must be the card that the test loads.
    try std.testing.expectEqual(link.remote_board, other.board);
    try std.testing.expectEqual(near_eth, other.remote_tile);
    try near.holdEthernetOnClose(near_eth);
    try far.holdEthernetOnClose(far_eth);
    defer tt.ethernet.stop(&near, near_eth) catch {};
    defer tt.ethernet.stop(&far, far_eth) catch {};

    var segments: [tt.Program.max_segments]tt.Program.Segment = undefined;
    const program: tt.Program = .{
        .brisc = try tt.elf.image(@embedFile("relay_tile"), &segments),
        .args_address = tt.layout.args,
        .args_size_max = 28,
        .done_address = tt.layout.done,
    };
    const tiles = [_]tt.blackhole.Coord{tile};
    var sender = try tt.launcher.Launcher(tt.Device).load(&near, &tiles, &program);
    defer sender.stop() catch {};
    var receiver = try tt.launcher.Launcher(tt.Device).load(&far, &tiles, &program);
    defer receiver.stop() catch {};

    const data = tt.relay.receive_area;
    const flag = tt.relay.first_address;
    const credit = tt.relay.first_address + 16;
    const Case = struct { len: u32, rounds: u32 };
    for ([_]Case{ .{ .len = 16, .rounds = 100 }, .{ .len = 1024, .rounds = 100 }, .{ .len = tt.relay.buffer_size, .rounds = 1000 } }) |case| {
        for ([_]struct { *tt.Device, tt.blackhole.Coord, u32 }{ .{ &near, near_eth, credit }, .{ &far, far_eth, flag } }) |end| {
            const device, const eth, const word = end;
            try tt.ethernet.stop(device, eth);
            try tt.relay.load(device, eth);
            try device.write(eth, word, &@as([16]u8, @splat(0)));
            var cleared: [4]u8 = undefined;
            try device.read(eth, word, &cleared);
            try tt.ethernet.start(device, eth);
        }

        const send = [_]u32{ 0, @as(u32, near_eth.y) << 6 | near_eth.x, case.rounds, case.len, data, flag, credit };
        var receive = send;
        receive[0] = 1;
        receive[1] = @as(u32, far_eth.y) << 6 | far_eth.x;
        const io = std.testing.io;
        try receiver.start(&.{std.mem.sliceAsBytes(&receive)});
        const start = std.Io.Clock.awake.now(io);
        try sender.start(&.{std.mem.sliceAsBytes(&send)});
        try sender.wait(io, .fromSeconds(2));
        const ns = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
        try receiver.wait(io, .fromSeconds(1));
        const bytes = @as(u64, case.len) * case.rounds;
        std.debug.print("\nrelay: {d} rounds of {d} bytes in {d} us, {d} MB/s", .{ case.rounds, case.len, @divTrunc(ns, std.time.ns_per_us), @divTrunc(bytes * 1000, @as(u64, @intCast(ns))) });
    }
    try std.testing.expect((try tt.ethernet.link(&near, near_eth)) != null);
}

test "a tile writes into a tile of another card over PCIe" {
    // The far card closes last.
    var far = try tt.Device.open(2);
    defer far.close();
    var near = try tt.Device.open(0);
    defer near.close();
    try std.testing.expect(near.isP150a() and far.isP150a());
    try near.claim();
    try far.claim();
    try near.powerOn();
    try far.powerOn();
    try near.holdCoresOnClose(tile);

    const far_address = 0x20000;
    const peer = try near.mapPeer(&far, tile, far_address);

    const host = try near.allocHost(3 * 4096);
    defer near.freeHost(host) catch {};
    var segments: [tt.Program.max_segments]tt.Program.Segment = undefined;
    const program: tt.Program = .{
        .brisc = try tt.elf.image(@embedFile("host_copy"), &segments),
        .args_address = tt.layout.args,
        .args_size_max = 36,
        .done_address = tt.layout.done,
    };
    const tiles = [_]tt.blackhole.Coord{tile};
    var launcher = try tt.launcher.Launcher(tt.Device).load(&near, &tiles, &program);
    defer launcher.stop() catch {};

    const flag: *u32 = @ptrCast(@alignCast(host.bytes.ptr + 8192));
    const io = std.testing.io;
    for ([_]u32{ 64, 1536, 4096 }, 1..) |len, round| {
        const input = host.bytes[0..len];
        for (input, 0..) |*b, i| b.* = @truncate(round *% 131 +% i *% 7 +% 1);
        var out: [4096]u8 = @splat(0);
        try far.write(tile, far_address, out[0..len]);
        try far.read(tile, far_address, out[0..4]);

        const args = copyArgs(host.noc_address, peer, host.noc_address + 8192, len, @intCast(round));
        const start = std.Io.Clock.awake.now(io);
        try launcher.start(&.{std.mem.sliceAsBytes(&args)});
        try waitFlag(flag, @intCast(round));
        // The flag says that the near card sent the data, not that it landed.
        while (true) {
            try far.read(tile, far_address, out[0..len]);
            if (std.mem.eql(u8, input, out[0..len])) break;
            if (start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds() > 100 * std.time.ns_per_ms) break;
            try std.Io.sleep(io, .fromMicroseconds(5), .awake);
        }
        try std.testing.expectEqualSlices(u8, input, out[0..len]);
        std.debug.print("peer write: {d} bytes arrived\n", .{len});
        try launcher.wait(io, .fromMilliseconds(100));
    }
}

test "a bulk write puts an unaligned range in card memory" {
    var device = try tt.Device.open(0);
    defer device.close();
    try device.claim();
    try std.testing.expect(device.isP150a());
    try device.powerOn();

    const gpa = std.testing.allocator;
    const dram = tt.blackhole.dramTile(3);
    const address = 0x200_0000 + 5;
    const len = 5 * 1024 * 1024 + 7;

    // Each word is different, so a shift or a swap shows.
    const words = try gpa.alloc(u32, len / 4 + 1);
    defer gpa.free(words);
    for (words, 0..) |*word, i| word.* = @as(u32, @truncate(i)) *% 0x9E37_79B1;
    const data = std.mem.sliceAsBytes(words)[0..len];

    try device.write(dram, address - 4, "head");
    try device.write(dram, address + len, "tail");

    const io = std.testing.io;
    const start = std.Io.Clock.awake.now(io);
    try device.writeBulk(dram, address, data);
    const ns: f64 = @floatFromInt(start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds());
    std.debug.print("bulk write: {d} bytes in {d:.3} ms, {d:.1} MB/s\n", .{
        len,
        ns / 1e6,
        @as(f64, len) * 1e3 / ns,
    });

    const out = try gpa.alloc(u8, len);
    defer gpa.free(out);
    try device.read(dram, address, out);
    try std.testing.expectEqualSlices(u8, data, out);

    var edge: [4]u8 = undefined;
    try device.read(dram, address - 4, &edge);
    try std.testing.expectEqualStrings("head", &edge);
    try device.read(dram, address + len, &edge);
    try std.testing.expectEqualStrings("tail", &edge);
}
