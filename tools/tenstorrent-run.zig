//! Runs ELF images on one tile of a p150a and waits for the done word.

const std = @import("std");
const tt = @import("tenstorrent");
const blackhole = tt.blackhole;
const layout = tt.layout;

const max_ranges = 8;
const max_words = layout.args_size / 4;
const max_elf_size = 64 * 1024 * 1024;

const usage = std.fmt.comptimePrint(
    \\usage: tenstorrent-run [option ...] [ARG_WORD ...]
    \\  --card N                    card number (0)
    \\  --tile X,Y                  compute tile (1,2)
    \\  --timeout-ms N              time limit (1000)
    \\  --brisc FILE                ELF image for a core. Also --ncrisc,
    \\                              --trisc0, --trisc1 and --trisc2.
    \\  --write ADDRESS:FILE        write the file to tile memory before the start
    \\  --dump ADDRESS:LENGTH:FILE  read tile memory into the file after the run
    \\  --card-write BANK:ADDRESS:FILE
    \\                              write the file to card memory before the start
    \\  --card-dump BANK:ADDRESS:LENGTH:FILE
    \\                              read card memory into the file after the run
    \\  --read N                    after success, print N argument words
    \\Numbers are decimal or 0x. BANK is 0 to 7. ARG_WORDs go to 0x{x} and the
    \\done word is at 0x{x}. --write, --dump, --card-write and --card-dump can
    \\occur {d} times each. To link an ELF file, see "ELF files" in README.md.
    \\
, .{ layout.args, layout.done, max_ranges });

const Write = struct { address: u32, path: []const u8 };
const Dump = struct { address: u32, length: u32, path: []const u8 };
const CardWrite = struct { bank: u3, address: u64, path: []const u8 };
const CardDump = struct { bank: u3, address: u64, length: u64, path: []const u8 };

const Options = struct {
    card: u8 = 0,
    tile: blackhole.Coord = blackhole.tensix_tiles[0],
    timeout_ms: u32 = 1000,
    images: std.enums.EnumArray(blackhole.Core, ?[]const u8) = .initFill(null),
    read_words: u32 = 0,
    words: [max_words]u32 = undefined,
    word_count: usize = 0,
    writes: [max_ranges]Write = undefined,
    write_count: usize = 0,
    dumps: [max_ranges]Dump = undefined,
    dump_count: usize = 0,
    card_writes: [max_ranges]CardWrite = undefined,
    card_write_count: usize = 0,
    card_dumps: [max_ranges]CardDump = undefined,
    card_dump_count: usize = 0,
};

const ParseError = error{
    UnknownOption,
    MissingValue,
    NoImage,
    BadNumber,
    BadTile,
    BadRange,
    BadBank,
    OutsideTileMemory,
    OutsideCardMemory,
    TooManyWords,
    TooManyWrites,
    TooManyDumps,
    TooManyCardWrites,
    TooManyCardDumps,
};

const Flag = enum {
    card,
    tile,
    @"timeout-ms",
    brisc,
    ncrisc,
    trisc0,
    trisc1,
    trisc2,
    read,
    write,
    dump,
    @"card-write",
    @"card-dump",
};

fn parse(args: []const [:0]const u8) ParseError!Options {
    var options: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!std.mem.startsWith(u8, arg, "-")) {
            if (options.word_count == max_words) return error.TooManyWords;
            options.words[options.word_count] = try number(u32, arg);
            options.word_count += 1;
            continue;
        }
        if (!std.mem.startsWith(u8, arg, "--")) return error.UnknownOption;
        const flag = std.meta.stringToEnum(Flag, arg[2..]) orelse return error.UnknownOption;
        i += 1;
        if (i == args.len) return error.MissingValue;
        const value = args[i];
        switch (flag) {
            .card => options.card = try number(u8, value),
            .tile => options.tile = try parseTile(value),
            .@"timeout-ms" => options.timeout_ms = try number(u32, value),
            inline .brisc, .ncrisc, .trisc0, .trisc1, .trisc2 => |core| {
                options.images.set(@field(blackhole.Core, @tagName(core)), value);
            },
            .read => {
                options.read_words = try number(u32, value);
                if (options.read_words > (blackhole.l1_size - layout.args) / 4) return error.OutsideTileMemory;
            },
            .write => {
                if (options.write_count == max_ranges) return error.TooManyWrites;
                var rest: []const u8 = value;
                const address = try number(u32, try field(&rest));
                if (address >= blackhole.l1_size) return error.OutsideTileMemory;
                if (rest.len == 0) return error.BadRange;
                options.writes[options.write_count] = .{ .address = address, .path = rest };
                options.write_count += 1;
            },
            .dump => {
                if (options.dump_count == max_ranges) return error.TooManyDumps;
                var rest: []const u8 = value;
                const address = try number(u32, try field(&rest));
                const length = try number(u32, try field(&rest));
                if (@as(u64, address) + length > blackhole.l1_size) return error.OutsideTileMemory;
                if (rest.len == 0) return error.BadRange;
                options.dumps[options.dump_count] = .{ .address = address, .length = length, .path = rest };
                options.dump_count += 1;
            },
            .@"card-write" => {
                if (options.card_write_count == max_ranges) return error.TooManyCardWrites;
                var rest: []const u8 = value;
                const bank = try parseBank(try field(&rest));
                const address = try number(u64, try field(&rest));
                if (address >= blackhole.dram_bank_size) return error.OutsideCardMemory;
                if (rest.len == 0) return error.BadRange;
                options.card_writes[options.card_write_count] = .{ .bank = bank, .address = address, .path = rest };
                options.card_write_count += 1;
            },
            .@"card-dump" => {
                if (options.card_dump_count == max_ranges) return error.TooManyCardDumps;
                var rest: []const u8 = value;
                const bank = try parseBank(try field(&rest));
                const address = try number(u64, try field(&rest));
                const length = try number(u64, try field(&rest));
                const size = blackhole.dram_bank_size;
                if (address > size or length > size - address) return error.OutsideCardMemory;
                if (rest.len == 0) return error.BadRange;
                options.card_dumps[options.card_dump_count] = .{ .bank = bank, .address = address, .length = length, .path = rest };
                options.card_dump_count += 1;
            },
        }
    }
    for (options.images.values) |path| {
        if (path != null) return options;
    }
    return error.NoImage;
}

fn number(comptime T: type, text: []const u8) error{BadNumber}!T {
    return std.fmt.parseInt(T, text, 0) catch error.BadNumber;
}

/// Takes the text before the next colon. A path can contain colons.
fn field(rest: *[]const u8) error{BadRange}![]const u8 {
    const colon = std.mem.findScalar(u8, rest.*, ':') orelse return error.BadRange;
    defer rest.* = rest.*[colon + 1 ..];
    return rest.*[0..colon];
}

fn parseTile(text: []const u8) error{BadTile}!blackhole.Coord {
    const comma = std.mem.findScalar(u8, text, ',') orelse return error.BadTile;
    const x = number(u8, text[0..comma]) catch return error.BadTile;
    const y = number(u8, text[comma + 1 ..]) catch return error.BadTile;
    for (blackhole.tensix_tiles) |tile| {
        if (tile.x == x and tile.y == y) return tile;
    }
    return error.BadTile;
}

fn parseBank(text: []const u8) error{BadBank}!u3 {
    return std.fmt.parseInt(u3, text, 0) catch error.BadBank;
}

/// The launcher writes the jump, the arguments and the done word, and the
/// firmware area is taken, so a file must not use them.
fn checkWrite(address: u32, len: usize) error{ OutsideTileMemory, ReservedAddress }!void {
    const end = @as(u64, address) + len;
    if (end > blackhole.l1_size) return error.OutsideTileMemory;
    const reserved = [_][2]u32{
        .{ 0, 8 },
        .{ 0x10, 0x20 },
        .{ layout.args, layout.args + layout.args_size },
        .{ layout.done, layout.done + 4 },
    };
    for (reserved) |range| {
        if (address < range[1] and range[0] < end) return error.ReservedAddress;
    }
}

/// `launcher.stop` after each access finds a lost card, which a read does not.
fn putFiles(
    card: anytype,
    launcher: anytype,
    options: *const Options,
    data: []const []const u8,
    card_data: []const []const u8,
) !void {
    for (options.writes[0..options.write_count], data[0..options.write_count]) |write, bytes| {
        try card.write(options.tile, write.address, bytes);
        try launcher.stop();
    }
    for (options.card_writes[0..options.card_write_count], card_data[0..options.card_write_count]) |write, bytes| {
        try card.writeBulk(blackhole.dramTile(write.bank), write.address, bytes);
        try launcher.stop();
    }
}

/// False when a dump file could not be written.
fn collect(
    io: std.Io,
    dir: std.Io.Dir,
    gpa: std.mem.Allocator,
    card: anytype,
    launcher: anytype,
    options: *const Options,
    succeeded: bool,
    out: *std.Io.Writer,
    diag: *std.Io.Writer,
) !bool {
    var saved = true;
    for (options.dumps[0..options.dump_count]) |dump| {
        const bytes = try gpa.alloc(u8, dump.length);
        defer gpa.free(bytes);
        try card.read(options.tile, dump.address, bytes);
        try launcher.stop();
        if (!try save(io, dir, dump.path, bytes, diag)) saved = false;
    }
    for (options.card_dumps[0..options.card_dump_count]) |dump| {
        const bytes = try gpa.alloc(u8, @intCast(dump.length));
        defer gpa.free(bytes);
        const block: tt.memory.Block = .{ .bank = dump.bank, .address = dump.address, .size = dump.length };
        try tt.memory.read(card, block, 0, bytes);
        try launcher.stop();
        if (!try save(io, dir, dump.path, bytes, diag)) saved = false;
    }
    if (!succeeded) return saved;

    var chunk: [256]u8 = undefined;
    var done: u64 = 0;
    const size = @as(u64, options.read_words) * 4;
    while (done < size) {
        const bytes = chunk[0..@intCast(@min(chunk.len, size - done))];
        try card.read(options.tile, layout.args + done, bytes);
        try launcher.stop();
        var i: usize = 0;
        while (i < bytes.len) : (i += 4) {
            try out.print("0x{x:0>8}\n", .{std.mem.readInt(u32, bytes[i..][0..4], .little)});
        }
        done += bytes.len;
    }
    return saved;
}

fn save(io: std.Io, dir: std.Io.Dir, path: []const u8, bytes: []const u8, diag: *std.Io.Writer) !bool {
    dir.writeFile(io, .{ .sub_path = path, .data = bytes }) catch |err| {
        try diag.print("tenstorrent-run: {s}: {t}\n", .{ path, err });
        try diag.flush();
        return false;
    };
    return true;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const options = parse(args[1..]) catch |err| {
        std.debug.print("tenstorrent-run: {t}\n{s}", .{ err, usage });
        std.process.exit(1);
    };

    var buf: [1024]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buf);
    const out = &writer.interface;
    const status = run(init.io, arena, &options, out) catch |err| switch (err) {
        error.CardLost, error.DeviceGone => blk: {
            std.debug.print("card lost\n", .{});
            break :blk 2;
        },
        else => return err,
    };
    try out.flush();
    std.process.exit(status);
}

/// Returns the exit status. After `error.CardLost` it does not access the card.
fn run(io: std.Io, arena: std.mem.Allocator, options: *const Options, out: *std.Io.Writer) !u8 {
    const cwd = std.Io.Dir.cwd();

    var program: tt.Program = .{
        .args_address = layout.args,
        .args_size_max = layout.args_size,
        .done_address = layout.done,
    };
    var segments: [5][tt.Program.max_segments]tt.Program.Segment = undefined;
    for (std.enums.values(blackhole.Core)) |core| {
        const path = options.images.get(core) orelse continue;
        const file = try cwd.readFileAlloc(io, path, arena, .limited(max_elf_size));
        const image = try tt.elf.image(file, &segments[@backingInt(core)]);
        switch (core) {
            .brisc => program.brisc = image,
            .ncrisc => program.ncrisc = image,
            .trisc0 => program.trisc[0] = image,
            .trisc1 => program.trisc[1] = image,
            .trisc2 => program.trisc[2] = image,
        }
    }
    try program.check();

    var data: [max_ranges][]const u8 = undefined;
    for (options.writes[0..options.write_count], data[0..options.write_count]) |write, *bytes| {
        bytes.* = try cwd.readFileAlloc(io, write.path, arena, .limited(blackhole.l1_size + 1));
        try checkWrite(write.address, bytes.len);
    }
    var card_data: [max_ranges][]const u8 = undefined;
    for (options.card_writes[0..options.card_write_count], card_data[0..options.card_write_count]) |write, *bytes| {
        const room = blackhole.dram_bank_size - write.address;
        bytes.* = try cwd.readFileAlloc(io, write.path, arena, .limited64(room + 1));
        if (bytes.len > room) return error.OutsideCardMemory;
    }

    var device = tt.Device.open(options.card) catch |err| switch (err) {
        error.DeviceGone => {
            std.debug.print("no such card {d}\n", .{options.card});
            return 1;
        },
        else => return err,
    };
    defer device.close();
    if (!device.isP150a()) return error.NotP150a;
    device.claim() catch |err| switch (err) {
        error.CardInUse => {
            std.debug.print("card {d} is in use\n", .{options.card});
            return 1;
        },
        else => return err,
    };
    try device.powerOn();
    try device.holdCoresOnClose(options.tile);
    const tiles = [_]blackhole.Coord{options.tile};
    var launcher = try tt.launcher.Launcher(tt.Device).load(&device, &tiles, &program);
    try putFiles(&device, &launcher, options, &data, &card_data);
    try launcher.start(&.{std.mem.sliceAsBytes(options.words[0..options.word_count])});

    var status: u8 = 0;
    launcher.wait(io, .fromMilliseconds(options.timeout_ms)) catch |err| switch (err) {
        error.ProgramFailed, error.Timeout => {
            const failure = launcher.failure.?;
            try out.print("tile {d},{d}: {s}, code {d}\n", .{
                failure.tile.x,
                failure.tile.y,
                if (err == error.Timeout) "timeout" else "failure",
                failure.code,
            });
            try out.flush();
            status = 1;
        },
        else => return err,
    };

    var diag = std.Io.File.stderr().writer(io, &.{});
    if (!try collect(io, cwd, arena, &device, &launcher, options, status == 0, out, &diag.interface)) status = 1;
    return status;
}

test "no option gives the defaults" {
    const options = try parse(&.{ "--brisc", "a.elf" });
    try std.testing.expectEqual(0, options.card);
    try std.testing.expectEqual(blackhole.Coord{ .x = 1, .y = 2 }, options.tile);
    try std.testing.expectEqual(1000, options.timeout_ms);
    try std.testing.expectEqual(0, options.read_words);
    try std.testing.expectEqual(0, options.word_count);
    try std.testing.expectEqualStrings("a.elf", options.images.get(.brisc).?);
    try std.testing.expectEqual(null, options.images.get(.ncrisc));
}

test "all options and argument words" {
    const options = try parse(&.{
        "--card",   "2",      "--tile",   "14,11",       "--timeout-ms", "5",
        "--ncrisc", "n",      "--trisc0", "t0",          "--trisc1",     "t1",
        "--trisc2", "t2",     "--read",   "3",           "--write",      "0x40000:in:1",
        "41",       "0x1000", "--dump",   "64:0x20:out",
    });
    try std.testing.expectEqual(2, options.card);
    try std.testing.expectEqual(blackhole.Coord{ .x = 14, .y = 11 }, options.tile);
    try std.testing.expectEqual(5, options.timeout_ms);
    try std.testing.expectEqualStrings("t2", options.images.get(.trisc2).?);
    try std.testing.expectEqual(3, options.read_words);
    try std.testing.expectEqualSlices(u32, &.{ 41, 0x1000 }, options.words[0..options.word_count]);
    try std.testing.expectEqual(1, options.write_count);
    try std.testing.expectEqual(0x40000, options.writes[0].address);
    try std.testing.expectEqualStrings("in:1", options.writes[0].path);
    try std.testing.expectEqual(1, options.dump_count);
    try std.testing.expectEqual(64, options.dumps[0].address);
    try std.testing.expectEqual(0x20, options.dumps[0].length);
    try std.testing.expectEqualStrings("out", options.dumps[0].path);
}

test "bad command lines fail" {
    const cases = [_]struct { ParseError, []const [:0]const u8 }{
        .{ error.UnknownOption, &.{ "--brisk", "a" } },
        .{ error.UnknownOption, &.{"-1"} },
        .{ error.MissingValue, &.{"--brisc"} },
        .{ error.NoImage, &.{"1"} },
        .{ error.BadNumber, &.{"one"} },
        .{ error.BadNumber, &.{"0x100000000"} },
        .{ error.BadNumber, &.{ "--card", "256" } },
        .{ error.BadTile, &.{ "--tile", "1" } },
        .{ error.BadTile, &.{ "--tile", "8,2" } },
        .{ error.BadTile, &.{ "--tile", "1,2,3" } },
        .{ error.BadRange, &.{ "--write", "0x1000" } },
        .{ error.BadRange, &.{ "--write", "0x1000:" } },
        .{ error.BadRange, &.{ "--dump", "0x1000:4" } },
        .{ error.OutsideTileMemory, &.{ "--write", "0x180000:f" } },
        .{ error.OutsideTileMemory, &.{ "--dump", "0x17FFFF:2:f" } },
        .{ error.OutsideTileMemory, &.{ "--dump", "0xFFFFFFFF:0xFFFFFFFF:f" } },
        .{ error.OutsideTileMemory, &.{ "--read", "0x55C01" } },
        .{ error.BadRange, &.{ "--card-write", "0:0" } },
        .{ error.BadRange, &.{ "--card-write", "0:0:" } },
        .{ error.BadRange, &.{ "--card-dump", "0:0:4" } },
        .{ error.BadBank, &.{ "--card-write", "8:0:f" } },
        .{ error.BadBank, &.{ "--card-dump", "x:0:4:f" } },
        .{ error.OutsideCardMemory, &.{ "--card-write", "0:0xFF000000:f" } },
        .{ error.OutsideCardMemory, &.{ "--card-dump", "7:0xFEFFFFFF:2:f" } },
        .{ error.OutsideCardMemory, &.{ "--card-dump", "0:0xFFFFFFFFFFFFFFFF:0xFFFFFFFFFFFFFFFF:f" } },
    };
    for (cases) |case| try std.testing.expectError(case[0], parse(case[1]));
}

test "the number of words, writes and dumps has a limit" {
    var args: [2 + max_words + 1][:0]const u8 = @splat("7");
    args[0..2].* = .{ "--brisc", "a" };
    try std.testing.expectEqual(max_words, (try parse(args[0 .. args.len - 1])).word_count);
    try std.testing.expectError(error.TooManyWords, parse(&args));

    const writes: [max_ranges + 1][2][:0]const u8 = @splat(.{ "--write", "0:f" });
    try std.testing.expectError(error.TooManyWrites, parse(@ptrCast(&writes)));
    const dumps: [max_ranges + 1][2][:0]const u8 = @splat(.{ "--dump", "0:4:f" });
    try std.testing.expectError(error.TooManyDumps, parse(@ptrCast(&dumps)));
    const card_writes: [max_ranges + 1][2][:0]const u8 = @splat(.{ "--card-write", "0:0:f" });
    try std.testing.expectError(error.TooManyCardWrites, parse(@ptrCast(&card_writes)));
    const card_dumps: [max_ranges + 1][2][:0]const u8 = @splat(.{ "--card-dump", "0:0:4:f" });
    try std.testing.expectError(error.TooManyCardDumps, parse(@ptrCast(&card_dumps)));
}

test "a write stays in tile memory and off the arguments and the done word" {
    try checkWrite(layout.data, 4);
    try checkWrite(layout.args - 4, 4);
    try checkWrite(layout.done + 4, 4);
    try checkWrite(blackhole.l1_size - 4, 4);
    try std.testing.expectError(error.ReservedAddress, checkWrite(layout.args - 4, 5));
    try std.testing.expectError(error.ReservedAddress, checkWrite(layout.done, 1));
    try std.testing.expectError(error.ReservedAddress, checkWrite(0, blackhole.l1_size));
    try std.testing.expectError(error.OutsideTileMemory, checkWrite(blackhole.l1_size - 4, 5));
}

test "a write stays off the jump and the firmware area" {
    try checkWrite(8, 8);
    try checkWrite(0x20, 4);
    try std.testing.expectError(error.ReservedAddress, checkWrite(0, 1));
    try std.testing.expectError(error.ReservedAddress, checkWrite(7, 1));
    try std.testing.expectError(error.ReservedAddress, checkWrite(8, 9));
    try std.testing.expectError(error.ReservedAddress, checkWrite(0x1F, 1));
}

test "card memory options" {
    const options = try parse(&.{
        "--brisc",     "a",                  "--card-write", "7:0x1000:in:1",
        "--card-dump", "3:0xFEFFFFFC:4:out",
    });
    try std.testing.expectEqual(1, options.card_write_count);
    try std.testing.expectEqual(7, options.card_writes[0].bank);
    try std.testing.expectEqual(0x1000, options.card_writes[0].address);
    try std.testing.expectEqualStrings("in:1", options.card_writes[0].path);
    try std.testing.expectEqual(1, options.card_dump_count);
    try std.testing.expectEqual(3, options.card_dumps[0].bank);
    try std.testing.expectEqual(0xFEFFFFFC, options.card_dumps[0].address);
    try std.testing.expectEqual(4, options.card_dumps[0].length);
    try std.testing.expectEqualStrings("out", options.card_dumps[0].path);
}

/// It is the card and the launcher of one test.
const FakeCard = struct {
    lost: bool = false,
    writes: usize = 0,
    bulk_writes: usize = 0,

    pub fn write(card: *FakeCard, _: blackhole.Coord, _: u64, _: []const u8) !void {
        card.writes += 1;
    }

    pub fn writeBulk(card: *FakeCard, _: blackhole.Coord, _: u64, _: []const u8) !void {
        card.bulk_writes += 1;
    }

    pub fn read(_: *FakeCard, _: blackhole.Coord, _: u64, buf: []u8) !void {
        @memset(buf, 'x');
    }

    pub fn stop(card: *FakeCard) !void {
        if (card.lost) return error.CardLost;
    }
};

test "a lost card stops the writes" {
    const options = try parse(&.{ "--brisc", "a", "--write", "0x1000:f", "--card-write", "0:0:f" });
    var card: FakeCard = .{ .lost = true };
    const data: [max_ranges][]const u8 = @splat("abcd");
    try std.testing.expectError(error.CardLost, putFiles(&card, &card, &options, &data, &data));
    try std.testing.expectEqual(1, card.writes);
    card = .{};
    try putFiles(&card, &card, &options, &data, &data);
    try std.testing.expectEqual(1, card.writes);
    try std.testing.expectEqual(1, card.bulk_writes);
}

test "a lost card gives no dump file and no words" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var card: FakeCard = .{ .lost = true };
    var out_buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);

    for ([_][]const [:0]const u8{
        &.{ "--brisc", "a", "--dump", "0x1000:4:d" },
        &.{ "--brisc", "a", "--card-dump", "0:0:4:d" },
        &.{ "--brisc", "a", "--read", "2" },
    }) |args| {
        const options = try parse(args);
        const result = collect(io, tmp.dir, std.testing.allocator, &card, &card, &options, true, &out, &out);
        try std.testing.expectError(error.CardLost, result);
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "d", .{}));
    try std.testing.expectEqual(0, out.buffered().len);
}

test "a dump file that cannot be written does not stop the other output" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var card: FakeCard = .{};
    var out_buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var diag_buf: [256]u8 = undefined;
    var diag: std.Io.Writer = .fixed(&diag_buf);

    const options = try parse(&.{
        "--brisc",     "a",          "--dump",      "0:4:no/a", "--dump", "0:4:b",
        "--card-dump", "0:0:4:no/c", "--card-dump", "0:0:4:d",  "--read", "1",
    });
    try std.testing.expect(!try collect(io, tmp.dir, std.testing.allocator, &card, &card, &options, true, &out, &diag));
    for ([_][]const u8{ "b", "d" }) |path| {
        var bytes: [8]u8 = undefined;
        try std.testing.expectEqualStrings("xxxx", try tmp.dir.readFile(io, path, &bytes));
    }
    try std.testing.expectEqualStrings("0x78787878\n", out.buffered());
    try std.testing.expect(std.mem.find(u8, diag.buffered(), "no/a") != null);
    try std.testing.expect(std.mem.find(u8, diag.buffered(), "no/c") != null);
}
