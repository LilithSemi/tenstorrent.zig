# Copies a block from host memory to tile memory and back to a second host
# address, then writes a flag to a third host address.
#
# Arguments at 0x29000, one word each:
#   0 source low        1 source high
#   4 destination low   5 destination high
#   6 flag low          7 flag high
#   2 length in bytes   3 flag value       8 PCIe tile, y << 6 | x

.equ NIU,       0xFFB20000
.equ TARG_LO,   0x00
.equ TARG_MID,  0x04
.equ TARG_HI,   0x08
.equ RET_LO,    0x0C
.equ RET_MID,   0x10
.equ RET_HI,    0x14
.equ CTRL,      0x1C
.equ LEN,       0x20
.equ CMD_CTRL,  0x40
.equ WR_ACKS,   0x204
.equ RD_RESPS,  0x208
.equ ID_LOGICAL, 0x148

# A read, and a non posted write on static virtual channel 1.
.ifndef READ
.equ READ,  0x0000
.endif
.equ WRITE, 0x2092

.equ DATA, 0x40000
.equ FLAG, 0x41000

# Sends the request in TARG, RET and LEN, then waits until `counter` moves.
.macro send counter, ctrl
    li t0, \ctrl
    sw t0, CTRL(s0)
    lw t3, \counter(s0)
    addi t3, t3, 1
    fence
    li t0, 1
    sw t0, CMD_CTRL(s0)
1:  lw t0, CMD_CTRL(s0)
    andi t0, t0, 1
    bnez t0, 1b
2:  lw t0, \counter(s0)
    bne t0, t3, 2b
.endm

.globl _start
_start:
    # The core can have old arguments in its data cache.
    fence
    li s0, NIU
    li s1, 0x29000
    lw s2, ID_LOGICAL(s0)
    li t0, 0xFFF
    and s2, s2, t0
    lw s3, 32(s1)
    lw s4, 8(s1)
3:  lw t0, CMD_CTRL(s0)
    andi t0, t0, 1
    bnez t0, 3b

    # Source to tile memory.
    lw t0, 0(s1)
    sw t0, TARG_LO(s0)
    lw t0, 4(s1)
    sw t0, TARG_MID(s0)
    sw s3, TARG_HI(s0)
    li t0, DATA
    sw t0, RET_LO(s0)
    sw zero, RET_MID(s0)
    sw s2, RET_HI(s0)
    sw s4, LEN(s0)
    send RD_RESPS, READ

    # Tile memory to destination.
    li t0, DATA
    sw t0, TARG_LO(s0)
    sw zero, TARG_MID(s0)
    sw s2, TARG_HI(s0)
    lw t0, 16(s1)
    sw t0, RET_LO(s0)
    lw t0, 20(s1)
    sw t0, RET_MID(s0)
    sw s3, RET_HI(s0)
    sw s4, LEN(s0)
    send WR_ACKS, WRITE

    # The flag, after the data write has its acknowledgement.
    li t0, FLAG
    lw t1, 12(s1)
    sw t1, 0(t0)
    # The read makes sure that the flag is in tile memory before the NIU reads it.
    lw t1, 0(t0)
    addi t1, t1, 0
    fence
    sw t0, TARG_LO(s0)
    lw t0, 24(s1)
    sw t0, RET_LO(s0)
    lw t0, 28(s1)
    sw t0, RET_MID(s0)
    li t0, 4
    sw t0, LEN(s0)
    send WR_ACKS, WRITE

    li t0, 0x2A000
    li t1, 1
    sw t1, 0(t0)
4:  j 4b
