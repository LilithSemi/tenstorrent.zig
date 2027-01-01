const std = @import("std");
const blackhole = @import("blackhole.zig");

const Program = @This();

pub const Segment = struct { address: u32, bytes: []const u8 };
pub const Image = struct { entry: u32, segments: []const Segment };
pub const max_segments = 8;

brisc: ?Image = null,
ncrisc: ?Image = null,
trisc: [3]?Image = .{ null, null, null },
args_address: u32,
args_size_max: u32,
done_address: u32,

pub const CheckError = error{
    NoImage,
    TooManySegments,
    OutsideTileMemory,
    ReservedAddress,
    Overlap,
    Misaligned,
    BadEntry,
};

pub fn image(program: *const Program, core: blackhole.Core) ?Image {
    return switch (core) {
        .brisc => program.brisc,
        .ncrisc => program.ncrisc,
        .trisc0 => program.trisc[0],
        .trisc1 => program.trisc[1],
        .trisc2 => program.trisc[2],
    };
}

const Range = struct { start: u64, end: u64 };

const Ranges = struct {
    items: [5 * max_segments + 4]Range = undefined,
    len: usize = 0,

    fn add(ranges: *Ranges, start: u32, size: u64) CheckError!void {
        if (size == 0) return;
        const range: Range = .{ .start = start, .end = @as(u64, start) + size };
        if (range.end > blackhole.l1_size) return error.OutsideTileMemory;
        for (ranges.items[0..ranges.len]) |other| {
            if (range.start < other.end and other.start < range.end) return error.Overlap;
        }
        ranges.items[ranges.len] = range;
        ranges.len += 1;
    }
};

pub fn check(program: *const Program) CheckError!void {
    var ranges: Ranges = .{};
    // The firmware area and the BRISC jump are taken before the program.
    ranges.add(0x10, 0x10) catch unreachable;
    if (program.brisc != null) ranges.add(0, 8) catch unreachable;

    if (program.args_address % 4 != 0 or program.done_address % 4 != 0) return error.Misaligned;
    ranges.add(program.args_address, program.args_size_max) catch |err| return reserved(err);
    ranges.add(program.done_address, 4) catch |err| return reserved(err);

    var images: usize = 0;
    for (std.enums.values(blackhole.Core)) |core| {
        const img = program.image(core) orelse continue;
        images += 1;
        if (img.segments.len > max_segments) return error.TooManySegments;
        var entry_found = false;
        for (img.segments) |segment| {
            try ranges.add(segment.address, segment.bytes.len);
            const end = @as(u64, segment.address) + segment.bytes.len;
            if (img.entry >= segment.address and @as(u64, img.entry) + 4 <= end) entry_found = true;
        }
        if (!entry_found or img.entry % 4 != 0) return error.BadEntry;
    }
    if (images == 0) return error.NoImage;
}

/// The arguments and the done word must not use a reserved address.
fn reserved(err: CheckError) CheckError {
    return if (err == error.Overlap) error.ReservedAddress else err;
}

const code = [_]u8{ 0x6F, 0, 0, 0 };

fn testProgram(address: u32, segments: *[1]Segment) Program {
    segments.* = .{.{ .address = address, .bytes = &code }};
    return .{
        .brisc = .{ .entry = address, .segments = segments },
        .args_address = 0x29000,
        .args_size_max = 64,
        .done_address = 0x2A000,
    };
}

test "a program in free tile memory passes" {
    var one: [1]Segment = undefined;
    try testProgram(0x1000, &one).check();
}

test "segments must stay out of reserved and used memory" {
    var one: [1]Segment = undefined;
    try std.testing.expectError(error.Overlap, testProgram(0x10, &one).check());
    try std.testing.expectError(error.Overlap, testProgram(0x4, &one).check());
    try std.testing.expectError(error.Overlap, testProgram(0x29000, &one).check());
    try std.testing.expectError(error.OutsideTileMemory, testProgram(blackhole.l1_size, &one).check());
}

test "done word must be aligned and clear of the firmware area" {
    var one: [1]Segment = undefined;
    var p = testProgram(0x1000, &one);
    p.done_address = 0x2A002;
    try std.testing.expectError(error.Misaligned, p.check());
    p.done_address = 0x14;
    try std.testing.expectError(error.ReservedAddress, p.check());
}

test "entry outside the image and an empty program fail" {
    var one: [1]Segment = undefined;
    var p = testProgram(0x1000, &one);
    p.brisc.?.entry = 0x2000;
    try std.testing.expectError(error.BadEntry, p.check());
    p.brisc = null;
    try std.testing.expectError(error.NoImage, p.check());
}

test "the four bytes at the entry must be inside one segment" {
    var one: [1]Segment = undefined;
    var p = testProgram(0x1000, &one);
    var segments = [_]Segment{.{ .address = 0x1000, .bytes = code[0..1] }};
    p.brisc.?.segments = &segments;
    try std.testing.expectError(error.BadEntry, p.check());

    segments[0].bytes = "123456";
    p.brisc.?.entry = 0x1004;
    try std.testing.expectError(error.BadEntry, p.check());

    segments[0].bytes = "12345678";
    try p.check();
}
