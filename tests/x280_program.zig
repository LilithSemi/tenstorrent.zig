//! Programs for the big cores: a greeting, a loop that never ends and memory
//! speed tests in the style of STREAM.

const std = @import("std");

/// The host writes this to the on chip memory and passes its address.
pub const Job = extern struct {
    op: Op,
    harts: u32,
    a: u64,
    b: u64,
    c: u64,
    /// The size of one array, a multiple of 512 times `harts`.
    bytes: u64,
    repeats: u64,

    /// `hello` returns the size of a vector register in bytes.
    pub const Op = enum(u32) { hello, spin, fill, read, write, copy, scalar_copy, triad, flush, leave };
};

const flush_line = 0x0201_0200;

export fn _start(hart: usize, job_address: u64) linksection(".text.start") callconv(.c) u64 {
    const job: *const volatile Job = @ptrFromInt(job_address);
    const part = job.bytes / job.harts;
    const at = part * hart;
    const a = job.a + at;
    const b = job.b + at;
    const c = job.c + at;
    for (0..job.repeats) |_| switch (job.op) {
        .hello => return asm volatile ("csrr %[size], vlenb"
            : [size] "=r" (-> u64),
        ),
        .spin => while (true) asm volatile ("nop"),
        // `a` is the start of the loader.
        .leave => asm volatile ("jr %[to]"
            :
            : [to] "r" (job.a),
        ),
        .fill => fill(a, part),
        .read => read(b, part),
        .write => write(a, part),
        .copy => copy(a, b, part),
        .scalar_copy => scalarCopy(a, b, part),
        .triad => triad(a, b, c, part),
        .flush => {
            // The lines go back to card memory, so none is written there later.
            for ([_]u64{ a, b, c }) |base| {
                var line = base;
                while (line < base + part) : (line += 64) @as(*volatile u64, @ptrFromInt(flush_line)).* = line;
            }
            asm volatile ("fence" ::: .{ .memory = true });
        },
    };
    return 0;
}

fn fill(address: u64, bytes: u64) void {
    const words: [*]u32 = @ptrFromInt(address);
    for (0..bytes / 4) |i| words[i] = @bitCast(@as(f32, 1.0));
}

fn read(address: u64, bytes: u64) void {
    asm volatile (
        \\mv t1, %[from]
        \\mv t2, %[left]
        \\1: vsetvli t0, zero, e64, m8, ta, ma
        \\vle64.v v0, (t1)
        \\add t1, t1, 512
        \\add t2, t2, -512
        \\bnez t2, 1b
        :
        : [from] "r" (address),
          [left] "r" (bytes),
        : .{ .x5 = true, .x6 = true, .x7 = true, .v0 = true, .v1 = true, .v2 = true, .v3 = true, .v4 = true, .v5 = true, .v6 = true, .v7 = true, .v8 = true, .v9 = true, .v10 = true, .v11 = true, .v12 = true, .v13 = true, .v14 = true, .v15 = true, .vl = true, .vtype = true, .memory = true });
}

fn write(address: u64, bytes: u64) void {
    asm volatile (
        \\mv t1, %[to]
        \\mv t2, %[left]
        \\vsetvli t0, zero, e64, m8, ta, ma
        \\vmv.v.i v0, 0
        \\1: vse64.v v0, (t1)
        \\add t1, t1, 512
        \\add t2, t2, -512
        \\bnez t2, 1b
        :
        : [to] "r" (address),
          [left] "r" (bytes),
        : .{ .x5 = true, .x6 = true, .x7 = true, .v0 = true, .v1 = true, .v2 = true, .v3 = true, .v4 = true, .v5 = true, .v6 = true, .v7 = true, .v8 = true, .v9 = true, .v10 = true, .v11 = true, .v12 = true, .v13 = true, .v14 = true, .v15 = true, .vl = true, .vtype = true, .memory = true });
}

fn copy(to: u64, from: u64, bytes: u64) void {
    asm volatile (
        \\mv t1, %[to]
        \\mv t3, %[from]
        \\mv t2, %[left]
        \\1: vsetvli t0, zero, e64, m8, ta, ma
        \\vle64.v v0, (t3)
        \\vse64.v v0, (t1)
        \\add t1, t1, 512
        \\add t3, t3, 512
        \\add t2, t2, -512
        \\bnez t2, 1b
        :
        : [to] "r" (to),
          [from] "r" (from),
          [left] "r" (bytes),
        : .{ .x5 = true, .x6 = true, .x7 = true, .v0 = true, .v1 = true, .v2 = true, .v3 = true, .v4 = true, .v5 = true, .v6 = true, .v7 = true, .v8 = true, .v9 = true, .v10 = true, .v11 = true, .v12 = true, .v13 = true, .v14 = true, .v15 = true, .vl = true, .vtype = true, .x28 = true, .memory = true });
}

fn scalarCopy(to: u64, from: u64, bytes: u64) void {
    asm volatile (
        \\mv t1, %[to]
        \\mv t3, %[from]
        \\mv t2, %[left]
        \\1: ld t0, 0(t3)
        \\ld t4, 8(t3)
        \\ld t5, 16(t3)
        \\ld t6, 24(t3)
        \\sd t0, 0(t1)
        \\sd t4, 8(t1)
        \\sd t5, 16(t1)
        \\sd t6, 24(t1)
        \\add t1, t1, 32
        \\add t3, t3, 32
        \\add t2, t2, -32
        \\bnez t2, 1b
        :
        : [to] "r" (to),
          [from] "r" (from),
          [left] "r" (bytes),
        : .{ .x5 = true, .x6 = true, .x7 = true, .v0 = true, .v1 = true, .v2 = true, .v3 = true, .v4 = true, .v5 = true, .v6 = true, .v7 = true, .v8 = true, .v9 = true, .v10 = true, .v11 = true, .v12 = true, .v13 = true, .v14 = true, .v15 = true, .vl = true, .vtype = true, .x28 = true, .x29 = true, .x30 = true, .x31 = true, .memory = true });
}

/// a = b + 3 * c on 32 bit floats.
fn triad(a: u64, b: u64, c: u64, bytes: u64) void {
    asm volatile (
        \\mv t1, %[a]
        \\mv t3, %[b]
        \\mv t4, %[c]
        \\mv t2, %[left]
        \\li t0, 3
        \\fcvt.s.w ft0, t0
        \\1: vsetvli t0, zero, e32, m8, ta, ma
        \\vle32.v v0, (t3)
        \\vle32.v v8, (t4)
        \\vfmacc.vf v0, ft0, v8
        \\vse32.v v0, (t1)
        \\add t1, t1, 512
        \\add t3, t3, 512
        \\add t4, t4, 512
        \\add t2, t2, -512
        \\bnez t2, 1b
        :
        : [a] "r" (a),
          [b] "r" (b),
          [c] "r" (c),
          [left] "r" (bytes),
        : .{ .x5 = true, .x6 = true, .x7 = true, .v0 = true, .v1 = true, .v2 = true, .v3 = true, .v4 = true, .v5 = true, .v6 = true, .v7 = true, .v8 = true, .v9 = true, .v10 = true, .v11 = true, .v12 = true, .v13 = true, .v14 = true, .v15 = true, .vl = true, .vtype = true, .x28 = true, .x29 = true, .f0 = true, .memory = true });
}
