//! How this program reaches the tiles of a card. A transport gives windows into
//! tile address space, and `Device` does the rest. The target OS selects it.

const builtin = @import("builtin");

const selected = switch (builtin.os.tag) {
    .linux => @import("transport/kernel.zig"),
    else => @compileError("no transport for this target"),
};

pub const Transport = selected.Transport;
pub const Error = selected.Error;
pub const OpenError = selected.OpenError;

pub const types = @import("transport/types.zig");
