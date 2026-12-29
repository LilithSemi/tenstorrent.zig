const std = @import("std");
const tt = @import("tenstorrent");

pub fn main(init: std.process.Init) !void {
    var buf: [1024]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buf);
    const out = &writer.interface;
    var found: usize = 0;
    for (0..32) |i| {
        var device = tt.Device.open(@intCast(i)) catch |err| {
            if (err != error.DeviceGone and err != error.Unexpected) try out.print("card {d}: {t}\n", .{ i, err });
            continue;
        };
        defer device.close();
        found += 1;
        const info = device.t.info;
        try out.print("card {d}: {x:0>4}:{x:0>4} subsystem {x:0>4} bus {x:0>2}\n", .{
            i, info.vendor_id, info.device_id, info.subsystem_id, info.bus_dev_fn >> 8,
        });
    }
    try out.print("{d} cards\n", .{found});
    try out.flush();
}
