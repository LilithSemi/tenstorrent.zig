# tenstorrent.zig

Userspace driver for Tenstorrent cards, written in Zig. It loads finished RISC-V
programs on compute tiles and Ethernet tiles and runs them. It does not compile
them.

## Requirements

- Linux with the tt-kmd 2.7.0 driver
- A Blackhole p150a card
- Zig 0.17.1 (`nix develop` gives it)

## Use

The module name is `tenstorrent`. This example runs one program on one tile.

```zig
const std = @import("std");
const tt = @import("tenstorrent");

pub fn main(init: std.process.Init) !void {
    const file = try std.Io.Dir.cwd().readFileAlloc(init.io, "add_one.elf", init.gpa, .limited(1 << 20));
    defer init.gpa.free(file);
    var segments: [tt.Program.max_segments]tt.Program.Segment = undefined;
    const program: tt.Program = .{
        .brisc = try tt.elf.image(file, &segments),
        .args_address = tt.layout.args,
        .args_size_max = 8,
        .done_address = tt.layout.done,
    };

    var device = try tt.Device.open(0);
    defer device.close();
    if (!device.isP150a()) return error.NotP150a;
    try device.powerOn();

    const tiles = [_]tt.blackhole.Coord{tt.blackhole.tensix_tiles[0]};
    try device.holdCoresOnClose(tiles[0]);
    var launcher = try tt.launcher.Launcher(tt.Device).load(&device, &tiles, &program);
    defer launcher.stop() catch {};

    const input: u32 = 41;
    try launcher.start(&.{std.mem.asBytes(&input)});
    try launcher.wait(init.io, .fromMilliseconds(100));

    var out: [4]u8 = undefined;
    try device.read(tiles[0], tt.layout.args + 4, &out);
    try launcher.stop();
    std.debug.print("{d}\n", .{std.mem.readInt(u32, &out, .little)});
}
```

- `load` checks the program, puts the cores in reset and writes the program. Do it
  one time, then use `start` as many times as necessary.
- `start` takes one argument slice for each tile, or no slices.
- `wait` returns after all tiles report success. `poll` does one check and does
  not block. After success, failure or a time limit, the cores are in reset.
  Other errors from `poll` do not stop the cores, so call `stop`.
- `wait` polls from the start. For a long run on many tiles, sleep first (see
  [Many tiles](#many-tiles)).
- `launcher.failure` gives the tile and the code after `error.ProgramFailed` or
  `error.Timeout`.
- `holdCoresOnClose` makes the driver put the cores of a tile in reset when the
  process stops, also when other programs keep the card on. Call it for each
  tile, after `powerOn`.
- At process exit the driver resets the held tiles before it unpins host memory.
  This needs the close order of Linux, which is not a promise.
- Close programs that hold tiles before a card reset. The driver still writes
  the tile when the old file closes.
- `Device.read` and `Device.write` give no error on a lost card. Reads return all
  ones. `launcher.stop()` returns `error.CardLost`, so call it after the reads to
  make sure that the data is good.

## Power

Call `powerOn` on each `Device` that reads or writes a compute tile. Without
it, `read` and `write` give `error.NotPowered`. An access to a tile with no
clock can take down the PCIe link.
`powerOn` gives `error.NotP150a` for a different card.

The compute tiles run at 800 MHz. `setClock(.full)` asks for 1350 MHz and
`setClock(.low)` ends the request, as `close` does. The new clock is there in
less than 2 ms. A p150a can draw about two times the power at the full clock.
The clock is one for the whole card, so it is also faster for other programs
that use the card.

## Card memory

`tt.memory.Allocator` gives blocks of card DRAM. The card has 8 banks. Call
`powerOn` before you read or write.

```zig
var allocator = try tt.memory.Allocator.init(gpa);
defer allocator.deinit();

const block = try allocator.alloc(1 << 20);
defer allocator.free(block) catch {};

try tt.memory.write(&device, block, 0, "hello");
var out: [5]u8 = undefined;
try tt.memory.read(&device, block, 0, &out);
```

- A block is in one bank. `alloc` takes the banks in turn.
- Block sizes are multiples of 64 bytes.
- `free` returns `error.InvalidBlock` for a block that is outside its bank or
  overlaps a free range.
- Use one allocator for each card. It does not know about other processes.
- As with `Device.read`, there is no error on a lost card.

`write` sends 4 bytes at a time, which is slow for large data. For card memory,
use `device.writeBulk(tt.blackhole.dramTile(block.bank), block.address, bytes)`.
It does not check the block bounds. It writes 16 bytes at a time through a write
combined window and reads the last word back. The data is then in card memory
if the card keeps the writes in order. They share one virtual channel for that,
but the hardware documents give no promise. It returns
`error.CardLost` if a read back shows a lost card, and `error.WriteNotSeen` if it
shows other data. It is for x86_64 and aarch64 hosts. It also works for tile
memory. Use `write` for registers.

## Host memory

Tiles can read and write host memory, so the host does not have to read results
from the card.

```zig
const host = try device.allocHost(1024 * 1024);
defer device.freeHost(host) catch {};
// Tiles use host.noc_address through tt.blackhole.pcie_tile.
```

- `bytes` is zeroed and pinned. The size goes up to a page multiple.
- There are 16 translation regions for each card, and one buffer takes one.
- With the IOMMU off, the kernel needs physically contiguous pages, so it can
  refuse a buffer of more than one page.
- Stop all cores that use a buffer before `freeHost` or `close`. The driver does
  not wait for them.

A tile program must obey these rules:

- Put bits 0 to 31 of the address in the low address register, bits 32 to 63 in
  the middle register, and `pcie_tile` in the coordinate register.
- Keep address bits 58 and 59 clear. They permit PCIe to reorder writes.
- To write data and then a flag, use non posted writes. Wait for the
  acknowledgement of all data writes, then write the flag. The host reads the
  flag with an acquire load.
- After a store to tile memory that the NoC then reads, load the same word
  before the send.

`tests/host_copy.s` does these steps.

## Ethernet between cards

Each Ethernet tile has a free second core that can send on the link.

```zig
const eth = tt.blackhole.eth_tiles[4];
const link = (try tt.ethernet.link(&device, eth)) orelse return error.NoLink;
// link.remote_board and link.remote_tile give the other end.
try tt.ethernet.load(&device, eth, image);
try device.holdEthernetOnClose(eth);
defer tt.ethernet.stop(&device, eth) catch {};
try tt.ethernet.start(&device, eth);
```

- `tests/eth_send.s` sends a block and then a flag into the tile memory of the
  other card. The other card needs no program. The end of the block can land
  after the flag, see [Sends from compute tiles](#sends-from-compute-tiles).
- The first core of the tile keeps the link up. The driver never changes its
  reset bit. `load` gives `error.CoreRunning` if the second core runs.
- Keep code and data below `0x70000` on both cards. The program sets the remote
  address, so nothing else checks it.
- The program uses send queue 0, which is also set up by the link firmware.
- If a link drops during a send, the queue can stay busy.

### Sends from compute tiles

`tt.relay` is a program for the second core that sends what compute tiles put in
its 8 slots. Run it at both ends of a link:

```zig
try tt.relay.load(&device, eth);
try device.holdEthernetOnClose(eth);
defer tt.ethernet.stop(&device, eth) catch {};
try tt.ethernet.start(&device, eth);
```

A compute tile writes data to a slot buffer of its Ethernet tile, then a 16 byte
`tt.relay.Request`. The receiver reads the flag and the data from the Ethernet
tile at its end. `lib/tenstorrent/relay.zig` gives the rules, and
`tests/relay_tile.s` is a sender and a receiver.

- The receiver waits until `tt.relay.pending_writes` read 0 after it sees the
  flag. The end of the data can land after the flag.
- The sender changes a buffer again only after the receiver has the data.
- The relay does not accept an address below `0x14000` or at `0x70000` and up.

## Big RISC-V cores

A p150a has 4 L2CPU tiles with 4 SiFive X280 harts each. `tt.l2cpu.boot` puts a
resident loader on a tile and releases the tile from reset. Then the host runs
programs on the harts as often as it wants:

```zig
try device.powerOn();
try tt.l2cpu.boot(&device, io, 0);
try tt.l2cpu.write(&device, 0, tt.l2cpu.protocol.program, image);
const run = try tt.l2cpu.run(&device, 0, hart, tt.l2cpu.protocol.program, arg);
const result = try tt.l2cpu.wait(&device, io, 0, hart, run, .fromSeconds(1));
```

`image` is a flat binary, linked at `tt.l2cpu.protocol.program`. Its first byte
is a function `fn (hart: usize, arg: u64) callconv(.c) u64`. After a timeout,
`tt.l2cpu.interrupt` ends the program. `tests/x280_program.zig` is a program in
Zig.

A large image, such as a kernel, goes to card memory with `tt.l2cpu.load`.
Card memory starts at `tt.l2cpu.dram_cached`. `run` can start it: the hart
number and `arg` arrive in the registers that RISC-V firmware expects for the
hart number and the device tree.

```
tenstorrent-l2cpu status CARD        read the state, change nothing
tenstorrent-l2cpu boot CARD TILE     start the loader
tenstorrent-l2cpu hello CARD TILE    run programs and interrupt a loop
tenstorrent-l2cpu stream CARD TILE   memory speed
tenstorrent-l2cpu mailbox CARD TILE  test firmware against a small monitor
tenstorrent-l2cpu memory CARD TILE   test the mapping of card memory
```

- A tile starts one time only. Only a reset of the full card puts it back.
- `boot` makes all 2 MiB of the L3 cache, so the tile has no on chip memory.
- The loader uses 1 MiB at 240 MiB of the card memory of the tile. Keep other
  data out of it.
- The harts stay out of reset after the host program ends, and a later program
  can give them work.
- Tiles 2 and 3 share their card memory, so only one of them can have the loader.
- A tile needs `powerOn` for reads and writes, as a compute tile does. A read
  without it probably took a card off the PCIe bus.

One tile reads and writes its card memory at 1.0 to 1.1 GB/s with 4 harts, and
at 0.8 to 1.0 GB/s with 1 hart. The cause of this limit is not known.

`tt.l2cpu.mailbox` is the layout for a virtual machine on a tile, where the
host runs the devices: a console, device accesses and interrupts. Firmware
imports it as the module `tenstorrent-mailbox`. It takes 1 MiB at 241 MiB of
the card memory, which `load` does not write. A monitor can test itself with
the firmware `mailbox-test-firmware`, a named path of this build.

`tt.l2cpu.mapMemory` maps 3.25 GiB of the card memory of a tile, from
`tt.l2cpu.dram_cached`. `tt.l2cpu.idle` is true if a tile still runs the loader
and can be used without a new `boot`.

`dts/blackhole-x280.dts` describes one tile as such a machine, for firmware
that takes a device tree. The named path `x280-device-tree` gives it to other
builds.

## Many cards

`device.claim()` returns `error.CardInUse` if another program has claimed the
card. The claim ends at `close`, also after a crash. It only stops programs that
call `claim`. Call it on one `Device` for each card, before the first write.

Each `Device.open(index)` is one card, with its own `Launcher`, card memory
allocator and host buffers. A `Device` is not safe for use from two threads.

One host buffer can go to more than one card. Each card gets its own address for
the same memory:

```zig
const host = try first.allocHost(size);
defer first.freeHost(host) catch {};
const shared = try second.mapHost(host.bytes);
defer second.unmapHost(shared) catch {};
// Tiles of `first` use host.noc_address, tiles of `second` shared.noc_address.
```

Stop the cores of a card before `unmapHost` for that card.

A write to a card returns before it lands. If a second card or a link depends
on it, read from the first card before you continue.

## PCIe between cards

A tile can write to the memory of a tile on a different card through PCIe. No
Ethernet link is necessary, so this also works between cards with no cable.

```zig
const address = try first.mapPeer(&second, tile, tt.layout.data);
// A tile of `first` writes to `address` through tt.blackhole.pcie_tile.
```

- The address is good to the end of its 2 MiB block.
- Call `powerOn` on the second card first.
- Close the first card before the second. A window of a closed card can point to
  a new target while the first card still writes.
- The acknowledgement of a write does not show that the data is in the second
  card, and a later write can land first. To send data and then a flag: write the
  data, wait for the acknowledgements, read 4 bytes of it back through the same
  address and wait for them, then write the flag. A read does not pass the writes
  before it.

### PCIe or the relay

Rates from tiles of one card to tiles of a second card, on one server:

| | PCIe | Relay |
|---|---|---|
| 1 tile, 16 KiB blocks | 20 GB/s | 10 GB/s |
| 4 tiles, 16 KiB blocks | 21 GB/s | 39 GB/s on 4 links |
| 4 tiles, 1 KiB blocks | 21 GB/s | 3 GB/s on 4 links |
| Round trip of a flag | 1.7 us | 2.4 us |

`zig build bench-hw -Dtarget=x86_64-linux` builds the benchmark.

## Many tiles

`writeAll` sends one write to the tile memory of all 120 tiles:

```zig
try device.writeAll(tt.layout.data, input, .posted);
try device.writeAll(go_address, std.mem.asBytes(&index), .ordered);
```

- Call `powerOn` first. A tile with no clock stops a multicast, and then only a
  reset helps.
- Addresses and lengths are multiples of 4.
- Host memory writes before the call are visible to a tile that sees its data.
- `.ordered` is slow. A tile gets the data of one `.ordered` call before the
  data of the next. In one test it gave 77 MB/s.
- `.posted` is fast, 4 to 7 GB/s in tests. The hardware gives no order in this
  mode. A later write, also an `.ordered` one, can reach a tile first. The tile
  must check that the data is complete, for example with a sequence number in
  each block.
- `writeBulk` to one tile reads back its last word before it returns, so a later
  `writeAll` comes after it.

`Launcher.stop` writes all tiles before it reads, and returns
`error.NotStopped` if a core is not in reset.

A program that uses many tiles must obey these rules:

- The host does not read from the card while the tiles move large amounts of
  data. Sleep for the expected run time, then poll. One card lost its PCIe link
  when the host read in a tight loop while 60 tiles read card memory.
- Each card memory bank has three ports, at `y`, `y + 1` and `y + 2` of
  `dramTile(bank)`. Spread the reads over all three. In one test, one port for
  each bank gave 233 GB/s and three ports gave 500 GB/s with 120 tiles.
- Spread the tiles over the grid. In one test, the first 8 entries of
  `tensix_tiles`, which are in one column, gave 64 GB/s and 8 spread tiles gave
  97 GB/s.

## Programs

A `Program` has one optional image for each core (`brisc`, `ncrisc` and three
`trisc`). Each image has an entry address and segments.

`load` rejects a program that does not obey these limits:

- There is at least one image.
- There are at most 8 segments for each image.
- Segments, arguments and the done word are in tile memory (1536 KiB) and do not
  overlap.
- Addresses `0x10` to `0x1F` are not used. With a BRISC image, addresses `0x0` to
  `0x7` are not used.
- `args_address` and `done_address` are multiples of 4.
- The entry is a multiple of 4 and is in a segment.

The program must obey these rules:

- It has no relocations. All addresses are final.
- It does a `fence` before it reads arguments or data that the host or the NoC
  wrote, because the core can keep old values in its data cache.
- Each core sets its own stack pointer in local data RAM and copies what it needs
  there.
- It writes the done word last, after a fence. `1` is success. `0` is not done
  and `0xFFFFFFFF` is a lost card. All other values are failure codes.
- It does not depend on the first value of data that it changes, because `start`
  does not write the segments again.
- Its start code clears the zero filled memory (`.bss`). The driver does not load
  it and does not check it for overlap.

`tt.layout` has default addresses for code, arguments, the done word and data.

## ELF files

`tt.elf.image` takes a 32 bit RISC-V executable. Object files are not accepted.

Use a linker script. Without one, the linker adds a loadable segment for the ELF
headers below the code. That segment uses tile memory, and at image base 0 it
overlaps the reserved addresses.

`link.ld`:

```
ENTRY(_start)
PHDRS { text PT_LOAD; data PT_LOAD; }
SECTIONS {
    . = 0x1000;
    .text : { *(.text*) } :text
    .data : { *(.rodata*) *(.srodata*) *(.data*) *(.sdata*) } :data
    .bss : {
        . = ALIGN(4);
        __bss_start = .;
        *(.sbss*) *(.bss*)
        . = ALIGN(4);
        __bss_end = .;
    } :data
}
```

The start code clears the memory from `__bss_start` to `__bss_end`.

`add_one.s` reads the first argument, adds 1 and writes the result after it. It
has no `.bss`, so it clears nothing:

```
.globl _start
_start:
    lui t0, 0x29
    lw t1, 0(t0)
    addi t1, t1, 1
    sw t1, 4(t0)
    fence
    lui t0, 0x2a
    li t1, 1
    sw t1, 0(t0)
1:  j 1b
```

```sh
zig build-exe -target riscv32-freestanding -mcpu=generic_rv32+m -T link.ld add_one.s -femit-bin=add_one.elf
```

The cores do not have the compressed instructions (the C extension). Do not use
`baseline_rv32`, which includes them.

## Tools and tests

These steps do not open a card:

```sh
zig build test
zig build check -Dtarget=x86_64-linux
```

`zig build` makes `zig-out/bin/tenstorrent-info`, which lists the cards,
`zig-out/bin/tenstorrent-run` and `zig-out/bin/tenstorrent-l2cpu`.

### tenstorrent-run

It runs ELF images on one tile, so you can test a program without other code.
See [ELF files](#elf-files) for how to link one.

```sh
tenstorrent-run --brisc add_one.elf --read 2 41
```

This prints `0x00000029` and `0x0000002a`. The words after the options go to
`tt.layout.args`, and `--read` prints words from there. `--write ADDRESS:FILE`
puts a file in tile memory before the start. `--dump ADDRESS:LENGTH:FILE` saves
tile memory after the run, also after a failure or a time limit.
`--card-write BANK:ADDRESS:FILE` and `--card-dump BANK:ADDRESS:LENGTH:FILE` do
the same for card memory. `BANK` is 0 to 7. Run it with no arguments to see all
options.

`--write` does not accept a file that overlaps the arguments, the done word,
`0x0` to `0x7` or `0x10` to `0x1F`.

The exit status is 0 after success, 1 after a failure and 2 if the card is lost.
A dump file that cannot be written is a failure. The other dumps and `--read`
still occur.

### Without a card

`tt.sim` runs the same programs on [ttsim](https://github.com/tenstorrent/ttsim),
the public simulator of Tenstorrent. Build its `libttsim.so` first. The program
must use libc:

```zig
var simulator: tt.sim.Simulator = undefined;
try simulator.init("libttsim.so", .{});
defer simulator.deinit();
var device = try simulator.open(0);
defer device.close();
```

- The caller owns the `Simulator`. Devices point to it, so it must not move after
  `init`. The library has one state for each process, so a second `init`
  gives `error.AlreadyRunning` until `deinit`.
- `simulator.open` gives a `tt.sim.Device`, with the same functions as `tt.Device`.
  `mapLarge` gives `error.Unsupported`.
- No time passes by itself. The chips run in `simulator.advance(clocks)` and
  for `Options.read_clocks` in each read of a tile, so `Launcher.wait` works. A loop
  that looks at host memory must call `advance`.
- A program that does something that the hardware does not define ends the process
  with a message.
- The simulator does all writes at once, so it does not find a missing wait for an
  acknowledgement. `Options.peer_delay` makes writes between cards land late and in
  any order.
- The clock counts are not those of a card.

This tool checks the driver this way:

```sh
zig build sim
zig-out/bin/tenstorrent-sim PATH/libttsim.so
```

A build for another x86_64 host needs `-Dtarget=x86_64-linux-gnu`. With
`x86_64-linux` the tool is static and cannot open the library.

The hardware tests open all four cards. Do not run them while another program
uses a card. `-Dtest-filter=TEXT` builds only the tests with that text. Build
them, copy the binary to the host that has the card and run it there:

```sh
zig build test-hw -Dtarget=x86_64-linux
scp zig-out/bin/tenstorrent-hw-test user@card-host:
ssh user@card-host ./tenstorrent-hw-test
```

### Tested on hardware

These were tested on p150a cards:

- Tile memory
- Card memory in all 8 banks
- `writeBulk` from an x86_64 host
- BRISC start with new arguments
- TRISC0 to TRISC2 start
- NCRISC start
- Many starts on one load with NCRISC and TRISC0 to TRISC2
- 120 tiles at the same time, released by the caller's own start sequence
- One tile that reads and writes host memory with the IOMMU on, 1536 bytes for
  500 rounds
- Up to 120 tiles that stay running and write results into one host buffer
- One host buffer on four cards, one tile on each, for 200 rounds
- `writeAll` to all 120 tiles in both orders, with the tiles idle
- `claim` on cards 0 and 2
- A killed program with held tiles, and one killed during an Ethernet send
- One program on all 120 compute tiles
- Ethernet from card 0 to card 2 on one link, 16 bytes to 256 KiB. 1 GB in
  256 KiB sends went at 49 GB/s
- PCIe writes from a tile on card 0 to a tile on card 2, 64 to 4096 bytes
- The relay from a tile on card 0 to a tile on card 2 on one slot, 16 bytes to
  16 KiB, 1000 rounds
- One L2CPU tile with the loader: programs on 4 harts, an interrupt of an endless
  loop and the memory speed test
- PCIe and the relay between cards 0 and 2 with `zig build bench-hw`, all 4 links

These were not tested on hardware:

- Many tiles on more than one card at the same time
- A lost card while other cards run
- Host memory with the IOMMU off
- A process that dies while a tile writes to host memory
- A loader on more than one L2CPU tile at the same time
