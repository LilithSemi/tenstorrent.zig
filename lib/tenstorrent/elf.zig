//! Makes a program image from a 32 bit RISC-V ELF file. The segments point into the file.

const std = @import("std");
const Program = @import("Program.zig");

pub const Error = error{ InvalidElf, UnsupportedElf, TooManySegments };

/// Zero filled memory is not loaded. The start code of the program clears it.
pub fn image(bytes: []const u8, segments: *[Program.max_segments]Program.Segment) Error!Program.Image {
    var reader = std.Io.Reader.fixed(bytes);
    const header = std.elf.Header.read(&reader) catch return error.InvalidElf;
    if (header.is_64 or header.endian != .little or header.machine != .RISCV) return error.UnsupportedElf;
    if (header.type != .EXEC) return error.UnsupportedElf;
    if (header.phentsize != @sizeOf(std.elf.Elf32.Phdr)) return error.InvalidElf;
    const table_end = std.math.add(u64, header.phoff, @as(u64, header.phnum) * @sizeOf(std.elf.Elf32.Phdr)) catch return error.InvalidElf;
    if (table_end > bytes.len) return error.InvalidElf;

    var count: usize = 0;
    var it = header.iterateProgramHeadersBuffer(bytes);
    while (it.next() catch return error.InvalidElf) |phdr| {
        if (phdr.type != .LOAD) continue;
        if (phdr.filesz > phdr.memsz) return error.InvalidElf;
        if (phdr.filesz == 0) continue;
        if (phdr.offset > bytes.len or phdr.filesz > bytes.len - phdr.offset) return error.InvalidElf;
        if (count == segments.len) return error.TooManySegments;
        segments[count] = .{
            .address = std.math.cast(u32, phdr.paddr) orelse return error.InvalidElf,
            .bytes = bytes[@intCast(phdr.offset)..][0..@intCast(phdr.filesz)],
        };
        count += 1;
    }
    if (count == 0) return error.InvalidElf;
    return .{
        .entry = std.math.cast(u32, header.entry) orelse return error.InvalidElf,
        .segments = segments[0..count],
    };
}

/// A file header, one program header and 4 bytes of code.
fn testElf() [88]u8 {
    var f: [88]u8 = @splat(0);
    @memcpy(f[0..7], "\x7fELF\x01\x01\x01");
    put16(&f, 16, 2); // executable
    put16(&f, 18, 243); // RISC-V
    put32(&f, 20, 1);
    put32(&f, 24, 0x1000); // entry
    put32(&f, 28, 52); // program header offset
    put16(&f, 40, 52);
    put16(&f, 42, 32);
    put16(&f, 44, 1);
    put32(&f, 52, 1); // loadable
    put32(&f, 56, 84); // file offset
    put32(&f, 60, 0x1000);
    put32(&f, 64, 0x1000);
    put32(&f, 68, 4);
    put32(&f, 72, 4);
    put32(&f, 84, 0x6F);
    return f;
}

fn put16(file: []u8, at: usize, value: u16) void {
    std.mem.writeInt(u16, file[at..][0..2], value, .little);
}

fn put32(file: []u8, at: usize, value: u32) void {
    std.mem.writeInt(u32, file[at..][0..4], value, .little);
}

fn expectImageError(expected: Error, file: []const u8) !void {
    var segments: [Program.max_segments]Program.Segment = undefined;
    try std.testing.expectError(expected, image(file, &segments));
}

test "a loadable segment becomes an image segment" {
    const file = testElf();
    var segments: [Program.max_segments]Program.Segment = undefined;
    const img = try image(&file, &segments);
    try std.testing.expectEqual(@as(u32, 0x1000), img.entry);
    try std.testing.expectEqual(@as(usize, 1), img.segments.len);
    try std.testing.expectEqual(@as(u32, 0x1000), img.segments[0].address);
    try std.testing.expectEqualSlices(u8, "\x6F\x00\x00\x00", img.segments[0].bytes);
}

test "a segment past the end of the file fails" {
    var file = testElf();
    put32(&file, 68, 400);
    put32(&file, 72, 400);
    try expectImageError(error.InvalidElf, &file);
}

test "a segment with more file bytes than memory bytes fails" {
    var file = testElf();
    put32(&file, 72, 2);
    try expectImageError(error.InvalidElf, &file);
    put32(&file, 72, 0);
    try expectImageError(error.InvalidElf, &file);
}

test "a file with no loadable segment fails" {
    var file = testElf();
    put32(&file, 68, 0); // only zero filled memory
    try expectImageError(error.InvalidElf, &file);
    put32(&file, 68, 4);
    put32(&file, 52, 4); // a note
    try expectImageError(error.InvalidElf, &file);
    put16(&file, 44, 0);
    try expectImageError(error.InvalidElf, &file);
}

test "a file that is cut off or has no ELF magic fails" {
    var file = testElf();
    try expectImageError(error.InvalidElf, file[0..20]);
    put16(&file, 44, 2);
    try expectImageError(error.InvalidElf, file[0..83]);
    file[0] = 0;
    try expectImageError(error.InvalidElf, &file);
}

test "a file for a different machine fails" {
    var file = testElf();
    put16(&file, 18, 62); // x86-64
    try expectImageError(error.UnsupportedElf, &file);
}

test "more loadable segments than a program holds fail" {
    const count = Program.max_segments + 1;
    var file: [52 + count * 32 + 4]u8 = @splat(0);
    @memcpy(file[0..52], testElf()[0..52]);
    put16(&file, 44, count);
    for (0..count) |i| {
        const header = file[52 + i * 32 ..][0..32];
        @memcpy(header, testElf()[52..84]);
        put32(header, 4, file.len - 4);
    }
    try expectImageError(error.TooManySegments, &file);
}

test "a file that is not an executable fails" {
    var file = testElf();
    put16(&file, 16, 3); // shared object
    try expectImageError(error.UnsupportedElf, &file);
}

test "a program header size of a different class fails" {
    var file = testElf();
    put16(&file, 42, 56);
    try expectImageError(error.InvalidElf, &file);
}
