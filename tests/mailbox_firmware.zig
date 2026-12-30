//! A stand in for guest firmware, to test a monitor. Each hart reads the word at
//! the device address in `arg`. Hart 0 also reads and writes registers of a
//! virtio device there, prints what it sees and then echoes its input. All harts
//! end at `stop`.

const mailbox = @import("tenstorrent-mailbox");

const box: *volatile mailbox.Mailbox = @ptrFromInt(mailbox.address);

export fn _start(hart: usize, device: u64) linksection(".text.start") callconv(.c) u64 {
    if (box.magic != mailbox.magic or box.version != mailbox.version) return 1;
    const mine = &box.requests[hart];
    mine.state = .running;
    const magic = access(hart, false, device, 0);
    if (hart == 0) {
        line("magic ", magic);
        line("version ", access(hart, false, device + 4, 0));
        line("device ", access(hart, false, device + 8, 0));
        _ = access(hart, true, device + 0x70, 1);
        line("status ", access(hart, false, device + 0x70, 0));
    }
    while (box.stop == 0) {
        if (hart == 0) echo();
    }
    mine.state = .stopped;
    return 0;
}

fn access(hart: usize, is_write: bool, address: u64, data: u64) u64 {
    const request = &box.requests[hart];
    request.write = @intFromBool(is_write);
    request.bytes = 4;
    request.address = address;
    request.data = data;
    fence();
    const sequence = request.sequence +% 1;
    request.sequence = sequence;
    while (box.replies[hart].sequence != sequence) {
        if (box.stop != 0) return 0;
    }
    fence();
    return box.replies[hart].data;
}

fn echo() void {
    const ring = &box.input;
    const tail = ring.tail;
    if (ring.head == tail) return;
    fence();
    const byte = ring.data[tail % ring.data.len];
    fence();
    ring.tail = tail +% 1;
    put(byte);
}

fn line(name: []const u8, value: u64) void {
    for (name) |byte| put(byte);
    for (0..8) |i| put("0123456789abcdef"[@intCast(value >> @intCast(28 - 4 * i) & 0xF)]);
    put('\n');
}

fn put(byte: u8) void {
    const ring = &box.output;
    const head = ring.head;
    while (head -% ring.tail >= ring.data.len) {
        if (box.stop != 0) return;
    }
    ring.data[head % ring.data.len] = byte;
    fence();
    ring.head = head +% 1;
}

fn fence() void {
    asm volatile ("fence" ::: .{ .memory = true });
}
