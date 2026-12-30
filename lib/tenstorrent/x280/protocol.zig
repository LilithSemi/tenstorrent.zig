//! The layout that the host and the resident loader of an L2CPU tile share. It is
//! at 240 MiB of the card memory of the tile. Keep other data out of the 1 MiB
//! there while a loader runs.

const offset = 0x0F00_0000;
pub const size = 1 << 20;
/// The mailbox and the stacks, past the caches.
pub const data: u64 = 0x0000_3000_0000 + offset;
/// The loader and the programs, through the caches. The host writes them at the
/// same address, so that the harts see new code.
pub const code: u64 = 0x4000_3000_0000 + offset;
pub const commands: u64 = data + 0x1000;
pub const results: u64 = data + 0x1200;
pub const job: u64 = data + 0x1800;
/// One stack of 4 KiB for each hart, from this address.
pub const stacks: u64 = data + 0x4000;
pub const data_end: u64 = data + 0x1_0000;
/// Programs are linked here.
pub const program: u64 = code + 0x1_0000;
/// The registers of the software interrupts, one word for each hart.
pub const msip: u64 = 0x0200_0000;

/// The host writes `arg` and `entry` and then a new `sequence`.
pub const Command = extern struct {
    sequence: u32,
    _: u32 = 0,
    entry: u64,
    arg: u64,
    reserved: [5]u64 = @splat(0),
};

pub const Outcome = enum(u32) { returned, fault, interrupted, _ };

/// The hart writes `sequence` last, when the program of that number ends.
pub const Result = extern struct {
    sequence: u32,
    outcome: Outcome,
    value: u64,
    mcause: u64,
    mepc: u64,
    ready: u64,
    /// For the loader: the run that is active, with bit 32 set.
    running: u64,
    reserved: [2]u64 = @splat(0),
};

/// Changes with the loader, so that a host does not reuse an older one.
pub const ready = 0x5245_4145;

comptime {
    if (@sizeOf(Command) != 64 or @sizeOf(Result) != 64) @compileError("one line for each hart");
}
