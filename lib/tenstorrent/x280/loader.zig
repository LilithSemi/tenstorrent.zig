//! Stays on the 4 harts of an L2CPU tile and runs what the host asks for. A
//! fault or a software interrupt ends the program, and the hart waits again.

const std = @import("std");
const protocol = @import("protocol.zig");

/// Sets sp and puts the number of the hart in a0.
const own_stack = std.fmt.comptimePrint(
    \\csrr a0, mhartid
    \\andi a0, a0, 3
    \\li sp, {d}
    \\slli t0, a0, 12
    \\add sp, sp, t0
    \\
, .{protocol.stacks + 0x1000});

export fn _start() linksection(".text.start") callconv(.naked) noreturn {
    // FS and VS in mstatus permit float and vector instructions. MIE permits the
    // software interrupt that ends a program.
    asm volatile (
        \\csrw mie, zero
        \\csrwi 0x7c1, 0
        \\la t0, 2f
        \\csrw mtvec, t0
        \\li t0, 0x6608
        \\csrs mstatus, t0
        \\
    ++ own_stack ++
        \\call boot
        \\li t0, 8
        \\csrs mie, t0
        \\1:
        \\
    ++ own_stack ++
        \\call serve
        \\j 1b
        \\.balign 4
        \\2:
        \\
    ++ own_stack ++
        \\call trapped
        \\la t0, 1b
        \\csrw mepc, t0
        \\mret
    );
}

fn command(hart: usize) *volatile protocol.Command {
    return &@as([*]volatile protocol.Command, @ptrFromInt(protocol.commands))[hart];
}

fn result(hart: usize) *volatile protocol.Result {
    return &@as([*]volatile protocol.Result, @ptrFromInt(protocol.results))[hart];
}

/// Also runs when a program jumps back to the start of the loader. The run that
/// the program came from ends here.
export fn boot(hart: usize) callconv(.c) void {
    finish(hart, command(hart).sequence, .returned, 0);
    fence();
    result(hart).ready = protocol.ready;
}

export fn serve(hart: usize) callconv(.c) void {
    const sequence = command(hart).sequence;
    if (sequence == result(hart).sequence) return;
    fence();
    const entry: *const fn (usize, u64) callconv(.c) u64 = @ptrFromInt(command(hart).entry);
    // The host can have written new code at this address.
    asm volatile ("fence.i");
    const arg = command(hart).arg;
    result(hart).running = 1 << 32 | @as(u64, sequence);
    const value = entry(hart, arg);
    // An interrupt from here on waits, and then finds no active run.
    asm volatile ("csrci mstatus, 8");
    finish(hart, sequence, .returned, value);
    asm volatile ("csrsi mstatus, 8");
}

export fn trapped(hart: usize) callconv(.c) void {
    const cause = asm volatile ("csrr %[cause], mcause"
        : [cause] "=r" (-> u64),
    );
    const at = asm volatile ("csrr %[at], mepc"
        : [at] "=r" (-> u64),
    );
    const interrupt = cause >> 63 != 0;
    if (interrupt) {
        const id = asm volatile ("csrr %[id], mhartid"
            : [id] "=r" (-> usize),
        );
        @as([*]volatile u32, @ptrFromInt(protocol.msip))[id] = 0;
    }
    const running = result(hart).running;
    // An interrupt that comes after the end of a run changes no result.
    if (running == 0) return;
    result(hart).mcause = cause;
    result(hart).mepc = at;
    finish(hart, @truncate(running), if (interrupt) .interrupted else .fault, 0);
}

fn finish(hart: usize, sequence: u32, outcome: protocol.Outcome, value: u64) void {
    result(hart).running = 0;
    result(hart).outcome = outcome;
    result(hart).value = value;
    fence();
    result(hart).sequence = sequence;
}

fn fence() void {
    asm volatile ("fence" ::: .{ .memory = true });
}
