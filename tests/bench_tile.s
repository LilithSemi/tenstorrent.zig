# Times transfers to another card, through PCIe or through the relay.
#
# Arguments at 0x29000, one word each:
#   0 mode: 0 streams over PCIe, 1 streams through the relay, 2 and 3 are the
#     first and the second end of a round trip
#   1 Ethernet tile of this card, y << 6 | x, for the relay
#   2 count             3 length in bytes, a multiple of 16
#   4 destination low   5 destination high
#   6 flag address at the other end, for the relay
#   7 round trip goes through the relay
#   8 address of the word that the other end writes
#
# Over PCIe the destination is a peer address. Through the relay it is an
# address in the Ethernet tile of the other card, one block for each slot.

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
.equ READ,  0x0000
.equ WRITE, 0x2092

.equ PCIE,    24 << 6 | 19
.equ BLOCK,   0x40000
.equ REQUEST, 0x48000
.equ WORD,    0x49000
.equ SIGNAL,  0x49100

# Starts the request in TARG, RET and LEN.
.macro go ctrl
    li t0, \ctrl
    sw t0, CTRL(s0)
    fence
    li t0, 1
    sw t0, CMD_CTRL(s0)
1:  lw t0, CMD_CTRL(s0)
    andi t0, t0, 1
    bnez t0, 1b
.endm

# Waits until `counter` is at least `target`.
.macro reach counter, target
2:  lw t0, \counter(s0)
    sub t0, t0, \target
    bltz t0, 2b
.endm

.macro write local, mid, remote, coords, len
    sw \local, TARG_LO(s0)
    sw zero, TARG_MID(s0)
    sw s2, TARG_HI(s0)
    sw \remote, RET_LO(s0)
    sw \mid, RET_MID(s0)
    sw \coords, RET_HI(s0)
    sw \len, LEN(s0)
    go WRITE
    addi s10, s10, 1
.endm

# Reads 4 bytes at `remote` of the Ethernet tile into WORD and into `into`.
.macro fetch remote, into
    sw \remote, TARG_LO(s0)
    sw zero, TARG_MID(s0)
    sw s3, TARG_HI(s0)
    li t0, WORD
    sw t0, RET_LO(s0)
    sw zero, RET_MID(s0)
    sw s2, RET_HI(s0)
    li t0, 4
    sw t0, LEN(s0)
    go READ
    addi s11, s11, 1
    reach RD_RESPS, s11
    fence
    li t0, WORD
    lw \into, 0(t0)
.endm

# Puts a request in the slot at `request`.
.macro request len, data, flag, sequence, at
    li a1, REQUEST
    sw \len, 0(a1)
    sw \data, 4(a1)
    sw \flag, 8(a1)
    sw \sequence, 12(a1)
    lw t0, 12(a1)
    addi t0, t0, 0
    li a3, 16
    write a1, zero, \at, s3, a3
.endm

.globl _start
_start:
    fence
    li s0, NIU
    li s1, 0x29000
    lw s2, ID_LOGICAL(s0)
    li t0, 0xFFF
    and s2, s2, t0
    lw s3, 4(s1)
    lw s4, 8(s1)
    lw s5, 12(s1)
    lw s6, 16(s1)
    lw s7, 20(s1)
    lw s8, 24(s1)
    lw s9, 32(s1)
3:  lw t0, CMD_CTRL(s0)
    andi t0, t0, 1
    bnez t0, 3b
    # Counts of writes and reads that this core waits for.
    lw s10, WR_ACKS(s0)
    lw s11, RD_RESPS(s0)
    li a7, BLOCK
    lw t0, 0(s1)
    beqz t0, stream_pcie
    li t1, 1
    beq t0, t1, stream_relay
    j trip

stream_pcie:
    li a0, PCIE
4:  write a7, s7, s6, a0, s5
    addi s4, s4, -1
    bnez s4, 4b
    reach WR_ACKS, s10
    j success

# a4 counts the blocks. A slot is free when its status has the number of the
# block that used it before.
stream_relay:
    li a4, 0
5:  andi a5, a4, 7
    slli t1, a5, 5
    li a6, 0x11000
    add a6, a6, t1
    li t1, 8
    blt a4, t1, 7f
    addi t2, a6, 16
    addi a3, a4, -7
6:  fetch t2, t1
    bne t1, a3, 6b
7:  slli t1, a5, 14
    li t2, 0x20000
    add t2, t2, t1
    write a7, zero, t2, s3, s5
    reach WR_ACKS, s10
    add a0, s6, t1
    slli t1, a5, 4
    add a2, s8, t1
    addi a5, a4, 1
    request s5, a0, a2, a5, a6
    reach WR_ACKS, s10
    addi a4, a4, 1
    blt a4, s4, 5b
    # The last block in its slot.
    addi a5, a4, -1
    andi t1, a5, 7
    slli t1, t1, 5
    li t2, 0x11010
    add t2, t2, t1
8:  fetch t2, t1
    bne t1, a4, 8b
    j success

# a4 is the number of the round trip.
trip:
    li a4, 1
9:  lw t0, 0(s1)
    li t1, 3
    beq t0, t1, 11f
10: lw t0, 28(s1)
    bnez t0, 13f
    li a1, SIGNAL
    sw a4, 0(a1)
    lw t0, 0(a1)
    addi t0, t0, 0
    li a0, PCIE
    li a3, 4
    write a1, s7, s6, a0, a3
    j 14f
13: li a6, 0x11000
    request zero, zero, s8, a4, a6
14: reach WR_ACKS, s10
    lw t0, 0(s1)
    li t1, 3
    beq t0, t1, 15f
11: lw t0, 28(s1)
    bnez t0, 16f
12: fence
    lw t0, 0(s9)
    bne t0, a4, 12b
    j 17f
16: fetch s9, t1
    bne t1, a4, 16b
17: lw t0, 0(s1)
    li t1, 3
    beq t0, t1, 10b
15: addi a4, a4, 1
    bge s4, a4, 9b

success:
    fence
    li t0, 0x2A000
    li t1, 1
    sw t1, 0(t0)
18: j 18b
