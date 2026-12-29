# For the second core of an Ethernet tile. It sends what compute tiles put in
# its slots. `relay.zig` gives the layout and the rules.
#
# Each of the 8 slots has a request of 32 bytes at 0x11000: length, data
# address, flag address, sequence number, then the last sequence number that
# was handled. Its buffer of 16 KiB is at 0x20000.

.equ TXQ,    0xFFB90000
.equ CMD,    0x04
.equ STATUS, 0x08
.equ START,  0x14
.equ SIZE,   0x18
.equ DEST,   0x1C

# A write to the other chip that the hardware sends again until it arrives.
.equ WRITE_L1, 2

# The lowest and the highest address that the other tile accepts.
.equ FIRST, 0x14000
.equ END,   0x70000

# The read of CMD is necessary before each read of STATUS.
.macro idle
9:  lw t3, CMD(s0)
    lw t3, STATUS(s0)
    srli t3, t3, 16
    andi t3, t3, 1
    bnez t3, 9b
.endm

.macro send start, size, dest
    sw \start, START(s0)
    sw \size, SIZE(s0)
    sw \dest, DEST(s0)
    fence
    li t3, WRITE_L1
    sw t3, CMD(s0)
    idle
.endm

.globl _start
_start:
    li s0, TXQ
    li s4, 8
    li s8, FIRST
    li s9, END
    li s10, 0x4000
    li s11, 16
    idle
restart:
    li s3, 0
    li s5, 0x11000
    li s6, 0x20000
    li s7, 0x12000
slot:
    # The core can have an old request in its data cache.
    fence
    lw t0, 12(s5)
    # Numbers with bit 31 set are not permitted.
    bltz t0, next
    lw t1, 16(s5)
    slli t1, t1, 1
    srli t1, t1, 1
    beq t0, t1, next
    lw a0, 0(s5)
    lw a1, 4(s5)
    lw a2, 8(s5)

    # A wrong address must not reach the firmware or the program of the other tile.
    andi t2, a2, 15
    bnez t2, bad
    bltu a2, s8, bad
    addi t2, s9, -16
    bltu t2, a2, bad
    beqz a0, flag
    bltu s10, a0, bad
    andi t2, a0, 15
    bnez t2, bad
    andi t2, a1, 15
    bnez t2, bad
    bltu a1, s8, bad
    sub t2, s9, a0
    bltu t2, a1, bad

    send s6, a0, a1
flag:
    sw t0, 0(s7)
    # The read makes sure that the flag is in memory before the queue reads it.
    lw t2, 0(s7)
    addi t2, t2, 0
    send s7, s11, a2
    sw t0, 16(s5)
    j next
bad:
    li t2, 0x80000000
    or t2, t2, t0
    sw t2, 16(s5)
next:
    addi s3, s3, 1
    addi s5, s5, 32
    add s6, s6, s10
    addi s7, s7, 16
    bltu s3, s4, slot
    j restart
