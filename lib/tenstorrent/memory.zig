const std = @import("std");
const blackhole = @import("blackhole.zig");

pub const alignment = 64;

pub const Block = struct { bank: u3, address: u64, size: u64 };

const Hole = struct { address: u64, size: u64 };

pub const Allocator = struct {
    gpa: std.mem.Allocator,
    /// Free ranges of each bank, sorted by address.
    holes: [blackhole.dram_bank_count]std.ArrayList(Hole) = @splat(.empty),
    next_bank: u3 = 0,

    pub fn init(gpa: std.mem.Allocator) !Allocator {
        var self: Allocator = .{ .gpa = gpa };
        errdefer self.deinit();
        for (&self.holes) |*list| try list.append(gpa, .{ .address = 0, .size = blackhole.dram_bank_size });
        return self;
    }

    pub fn deinit(self: *Allocator) void {
        for (&self.holes) |*list| list.deinit(self.gpa);
    }

    /// Takes the banks in turn, so that large loads spread over them.
    pub fn alloc(self: *Allocator, size: u64) error{OutOfCardMemory}!Block {
        if (size == 0 or size > blackhole.dram_bank_size) return error.OutOfCardMemory;
        const rounded = std.mem.alignForward(u64, size, alignment);
        for (0..blackhole.dram_bank_count) |step| {
            const bank = self.next_bank +% @as(u3, @intCast(step));
            const list = &self.holes[bank];
            for (list.items, 0..) |*hole, i| {
                if (hole.size < rounded) continue;
                const block: Block = .{ .bank = bank, .address = hole.address, .size = rounded };
                hole.address += rounded;
                hole.size -= rounded;
                if (hole.size == 0) _ = list.orderedRemove(i);
                self.next_bank = bank +% 1;
                return block;
            }
        }
        return error.OutOfCardMemory;
    }

    /// `block` must be in its bank and must not overlap a free range.
    pub fn free(self: *Allocator, block: Block) error{ InvalidBlock, OutOfMemory }!void {
        const size = blackhole.dram_bank_size;
        if (block.size == 0 or block.address > size or block.size > size - block.address) return error.InvalidBlock;
        const list = &self.holes[block.bank];
        var i: usize = 0;
        while (i < list.items.len and list.items[i].address < block.address) i += 1;
        if (i < list.items.len and block.address + block.size > list.items[i].address) return error.InvalidBlock;
        if (i > 0 and list.items[i - 1].address + list.items[i - 1].size > block.address) return error.InvalidBlock;
        try list.insert(self.gpa, i, .{ .address = block.address, .size = block.size });
        if (i + 1 < list.items.len and block.address + block.size == list.items[i + 1].address) {
            list.items[i].size += list.orderedRemove(i + 1).size;
        }
        if (i > 0 and list.items[i - 1].address + list.items[i - 1].size == list.items[i].address) {
            list.items[i - 1].size += list.orderedRemove(i).size;
        }
    }
};

pub fn write(card: anytype, block: Block, offset: u64, bytes: []const u8) !void {
    if (offset > block.size or bytes.len > block.size - offset) return error.OutOfBounds;
    try card.write(blackhole.dramTile(block.bank), block.address + offset, bytes);
}

pub fn read(card: anytype, block: Block, offset: u64, buf: []u8) !void {
    if (offset > block.size or buf.len > block.size - offset) return error.OutOfBounds;
    try card.read(blackhole.dramTile(block.bank), block.address + offset, buf);
}

test "blocks take banks in turn and sizes round up" {
    var a = try Allocator.init(std.testing.allocator);
    defer a.deinit();
    const first = try a.alloc(1);
    const second = try a.alloc(65);
    try std.testing.expectEqual(@as(u3, 0), first.bank);
    try std.testing.expectEqual(@as(u3, 1), second.bank);
    try std.testing.expectEqual(@as(u64, 128), second.size);
}

test "free joins neighbors so a full bank fits again" {
    var a = try Allocator.init(std.testing.allocator);
    defer a.deinit();
    var blocks: [24]Block = undefined;
    for (&blocks) |*b| b.* = try a.alloc(64);
    for (blocks) |b| try a.free(b);
    for (a.holes) |list| try std.testing.expectEqual(@as(usize, 1), list.items.len);
    for (0..8) |_| _ = try a.alloc(blackhole.dram_bank_size);
    try std.testing.expectError(error.OutOfCardMemory, a.alloc(64));
}

test "free ranges stay sorted for any order of free and alloc" {
    var a = try Allocator.init(std.testing.allocator);
    defer a.deinit();
    var blocks: [5]Block = undefined;
    for (&blocks) |*b| {
        b.* = try a.alloc(64);
        // The next block comes from bank 0 again.
        a.next_bank = 0;
    }
    for ([_]usize{ 3, 1 }) |i| try a.free(blocks[i]);
    const list = &a.holes[0];
    try std.testing.expectEqual(@as(usize, 3), list.items.len);
    for (list.items[1..], list.items[0 .. list.items.len - 1]) |hole, before| {
        try std.testing.expect(before.address + before.size < hole.address);
    }
    const again = try a.alloc(64);
    try std.testing.expectEqual(blocks[1].address, again.address);
}

test "free rejects a block that is free" {
    var a = try Allocator.init(std.testing.allocator);
    defer a.deinit();
    const first = try a.alloc(128);
    a.next_bank = 0;
    const second = try a.alloc(128);
    a.next_bank = 0;
    _ = try a.alloc(128);
    try a.free(first);
    try std.testing.expectError(error.InvalidBlock, a.free(first));
    try a.free(second);
    try std.testing.expectError(error.InvalidBlock, a.free(second));
    // These overlap the free range from one side only.
    try std.testing.expectError(error.InvalidBlock, a.free(.{ .bank = 0, .address = 192, .size = 128 }));
    try std.testing.expectError(error.InvalidBlock, a.free(.{ .bank = 1, .address = 0, .size = 64 }));
    try std.testing.expectEqual(@as(usize, 2), a.holes[0].items.len);
}

test "free rejects a block outside its bank" {
    var a = try Allocator.init(std.testing.allocator);
    defer a.deinit();
    _ = try a.alloc(blackhole.dram_bank_size);
    const size = blackhole.dram_bank_size;
    for ([_]Block{
        .{ .bank = 0, .address = size, .size = 64 },
        .{ .bank = 0, .address = size - 64, .size = 128 },
        .{ .bank = 0, .address = std.math.maxInt(u64), .size = 64 },
        .{ .bank = 0, .address = 64, .size = std.math.maxInt(u64) },
        .{ .bank = 0, .address = 64, .size = 0 },
    }) |block| try std.testing.expectError(error.InvalidBlock, a.free(block));
    try std.testing.expectEqual(@as(usize, 0), a.holes[0].items.len);
}

test "write and read stay in the block" {
    const Card = struct {
        address: u64 = 0,

        pub fn write(card: *@This(), _: blackhole.Coord, address: u64, _: []const u8) !void {
            card.address = address;
        }

        pub fn read(card: *@This(), _: blackhole.Coord, address: u64, _: []u8) !void {
            card.address = address;
        }
    };
    var card: Card = .{};
    const block: Block = .{ .bank = 2, .address = 128, .size = 64 };
    var bytes: [8]u8 = @splat(0);
    try write(&card, block, 56, &bytes);
    try std.testing.expectEqual(@as(u64, 184), card.address);
    try read(&card, block, 0, &bytes);
    try std.testing.expectEqual(@as(u64, 128), card.address);
    try std.testing.expectError(error.OutOfBounds, write(&card, block, 57, &bytes));
    try std.testing.expectError(error.OutOfBounds, read(&card, block, std.math.maxInt(u64), &bytes));
}
