//! Default tile memory addresses. A caller gives them to its compiler.

const std = @import("std");
const blackhole = @import("blackhole.zig");

pub const code_size = 32 * 1024;
pub const brisc_code = 0x1000;
pub const ncrisc_code = 0x9000;
pub const trisc_code = [3]u32{ 0x11000, 0x19000, 0x21000 };
pub const args = 0x29000;
pub const args_size = 4096;
pub const done = 0x2A000;
pub const data = 0x40000;

comptime {
    std.debug.assert(brisc_code + code_size <= ncrisc_code);
    std.debug.assert(ncrisc_code + code_size <= trisc_code[0]);
    std.debug.assert(trisc_code[2] + code_size <= args);
    std.debug.assert(args + args_size <= done);
    std.debug.assert(done < data and data < blackhole.l1_size);
}
