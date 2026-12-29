# For the second core of an Ethernet tile. Sends a block from 0x20000 to the
# tile at the other end of the link, then a 16 byte flag.
#
# Arguments at 0x10000, one word each: remote data address, remote flag
# address, length in bytes, flag value, number of times to send the block (at
# least 1). The word at 0x10100 gets 1 at the end.

.equ TXQ,    0xFFB90000
.equ CMD,    0x04
.equ STATUS, 0x08
.equ START,  0x14
.equ SIZE,   0x18
.equ DEST,   0x1C

# A write to the other chip that the hardware sends again until it arrives.
.equ WRITE_L1, 2

.equ DATA, 0x20000
.equ FLAG, 0x10200

# Waits until the queue takes a new command. The read of CMD is necessary
# before each read of STATUS.
.macro idle
1:  lw t0, CMD(s0)
    lw t0, STATUS(s0)
    srli t0, t0, 16
    andi t0, t0, 1
    bnez t0, 1b
.endm

.macro send
    fence
    li t0, WRITE_L1
    sw t0, CMD(s0)
    idle
.endm

.globl _start
_start:
    fence
    li s0, TXQ
    li s1, 0x10000
    li s2, FLAG
    lw t1, 12(s1)
    sw t1, 0(s2)
    # The read makes sure that the flag is in memory before the queue reads it.
    lw t1, 0(s2)
    addi t1, t1, 0
    idle
    lw s3, 16(s1)
3:
    li t0, DATA
    sw t0, START(s0)
    lw t0, 8(s1)
    sw t0, SIZE(s0)
    lw t0, 0(s1)
    sw t0, DEST(s0)
    send
    addi s3, s3, -1
    bnez s3, 3b

    sw s2, START(s0)
    li t0, 16
    sw t0, SIZE(s0)
    lw t0, 4(s1)
    sw t0, DEST(s0)
    send

    li t0, 0x10100
    li t1, 1
    sw t1, 0(t0)
2:  j 2b
