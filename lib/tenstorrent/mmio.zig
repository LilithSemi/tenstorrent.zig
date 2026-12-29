//! `write` and `read` use 32 bit accesses, which device registers and tile memory
//! need. `writeVectors` is for card memory.

const std = @import("std");
const builtin = @import("builtin");

pub const Vector = @Vector(16, u8);

pub const Split = struct { head: usize, body: usize, tail: usize };

/// Splits a copy to `address` so that `body` starts and ends on a vector boundary.
pub fn split(address: u64, len: usize) Split {
    const size = @sizeOf(Vector);
    const head = @min(len, (size - address % size) % size);
    const body = std.mem.alignBackward(usize, len - head, size);
    return .{ .head = @intCast(head), .body = body, .tail = @intCast(len - head - body) };
}

/// `offset` and `bytes.len` must be multiples of the vector size.
pub fn writeVectors(window: [*]volatile Vector, offset: usize, bytes: []const u8) void {
    const size = @sizeOf(Vector);
    std.debug.assert(offset % size == 0 and bytes.len % size == 0);
    var i: usize = 0;
    while (i < bytes.len) : (i += size) window[(offset + i) / size] = bytes[i..][0..size].*;
}

/// Orders all accesses before this call ahead of the accesses after it. A store
/// fence alone lets the next load take its value from the store buffer.
pub fn fence() void {
    switch (builtin.cpu.arch) {
        .x86_64 => asm volatile ("mfence" ::: .{ .memory = true }),
        .aarch64 => asm volatile ("dsb sy" ::: .{ .memory = true }),
        else => @compileError("no memory fence for this architecture"),
    }
}

/// True if `word` holds `written` from byte `skip` on.
pub fn matches(word: [4]u8, skip: usize, written: []const u8) bool {
    return std.mem.eql(u8, word[skip..][0..written.len], written);
}

/// True if `read_back` shows a lost card and not the bytes in `written`.
pub fn isLost(read_back: u32, written: []const u8) bool {
    return read_back == 0xFFFF_FFFF and !std.mem.allEqual(u8, written, 0xFF);
}

pub fn write(window: [*]volatile u32, offset: usize, bytes: []const u8) void {
    var i: usize = 0;
    while (i < bytes.len) {
        const at = offset + i;
        const shift = at % 4;
        const n = @min(4 - shift, bytes.len - i);
        var word: [4]u8 = undefined;
        if (n != 4) word = std.mem.toBytes(window[at / 4]);
        @memcpy(word[shift..][0..n], bytes[i..][0..n]);
        window[at / 4] = std.mem.bytesToValue(u32, &word);
        i += n;
    }
}

pub fn read(window: [*]const volatile u32, offset: usize, buf: []u8) void {
    var i: usize = 0;
    while (i < buf.len) {
        const at = offset + i;
        const shift = at % 4;
        const n = @min(4 - shift, buf.len - i);
        const word = std.mem.toBytes(window[at / 4]);
        @memcpy(buf[i..][0..n], word[shift..][0..n]);
        i += n;
    }
}

test "an unaligned write keeps the bytes around it" {
    var words: [3]u32 = @splat(0xAAAA_AAAA);
    write(&words, 3, "123456");
    const bytes = std.mem.sliceAsBytes(&words);
    try std.testing.expectEqualSlices(u8, "\xAA\xAA\xAA123456\xAA\xAA\xAA", bytes);
    var out: [6]u8 = undefined;
    read(&words, 3, &out);
    try std.testing.expectEqualStrings("123456", &out);
}

fn expectSplit(address: u64, len: usize, head: usize, body: usize, tail: usize) !void {
    try std.testing.expectEqual(Split{ .head = head, .body = body, .tail = tail }, split(address, len));
}

test "split gives an unaligned start to the head" {
    try expectSplit(5, 11 + 32, 11, 32, 0);
}

test "split gives an unaligned end to the tail" {
    try expectSplit(16, 32 + 7, 0, 32, 7);
}

test "split of less than 16 bytes has no body" {
    try expectSplit(0, 15, 0, 0, 15);
    try expectSplit(3, 9, 9, 0, 0);
    try expectSplit(12, 9, 4, 0, 5);
}

test "split of nothing is empty" {
    try expectSplit(0, 0, 0, 0, 0);
    try expectSplit(5, 0, 0, 0, 0);
}

test "split of an exact multiple is all body" {
    try expectSplit(32, 48, 0, 48, 0);
}

test "a vector write keeps the vectors around it" {
    var vectors: [4]Vector = @splat(@splat(0xAA));
    const source = "-0123456789abcdefghijklmnopqrstuv";
    writeVectors(&vectors, 16, source[1..]);
    const bytes = std.mem.sliceAsBytes(&vectors);
    try std.testing.expectEqualSlices(u8, &@as([16]u8, @splat(0xAA)), bytes[0..16]);
    try std.testing.expectEqualStrings(source[1..], bytes[16..48]);
    try std.testing.expectEqualSlices(u8, &@as([16]u8, @splat(0xAA)), bytes[48..]);
}

test "a read back of all ones is a lost card only for other data" {
    try std.testing.expect(isLost(0xFFFF_FFFF, "abcd"));
    try std.testing.expect(isLost(0xFFFF_FFFF, "\xFF\x00"));
    try std.testing.expect(!isLost(0xFFFF_FFFF, "\xFF\xFF\xFF\xFF"));
    try std.testing.expect(!isLost(0x6463_6261, "abcd"));
}

test "a read back matches only the bytes that were written" {
    try std.testing.expect(matches("abcd".*, 0, "abcd"));
    try std.testing.expect(matches("abcd".*, 2, "cd"));
    try std.testing.expect(matches("abcd".*, 1, "bc"));
    try std.testing.expect(!matches("abcd".*, 0, "abce"));
    try std.testing.expect(!matches(@splat(0), 0, "abcd"));
}
