# Sends blocks to a tile of another card through the relay, or receives them.
#
# Arguments at 0x29000, one word each:
#   0 mode, 0 sends and 1 receives
#   1 Ethernet tile of this card, y << 6 | x
#   2 rounds          3 length in bytes
#   4 data address    5 flag address    6 credit address
#
# Word i of a block of round r is r << 16 ^ i. The receiver reports 2 on a
# wrong word.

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

.equ BLOCK,   0x40000
.equ REQUEST, 0x48000
.equ WORD,    0x49000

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

.macro write local, remote, len
    sw \local, TARG_LO(s0)
    sw zero, TARG_MID(s0)
    sw s2, TARG_HI(s0)
    sw \remote, RET_LO(s0)
    sw zero, RET_MID(s0)
    sw s3, RET_HI(s0)
    sw \len, LEN(s0)
    send WR_ACKS, WRITE
.endm

.macro read remote, local, len
    sw \remote, TARG_LO(s0)
    sw zero, TARG_MID(s0)
    sw s3, TARG_HI(s0)
    sw \local, RET_LO(s0)
    sw zero, RET_MID(s0)
    sw s2, RET_HI(s0)
    sw \len, LEN(s0)
    send RD_RESPS, READ
.endm

# Waits until the word at `remote` is s5.
.macro until remote
    li a1, WORD
    li a2, 16
3:  read \remote, a1, a2
    fence
    lw t0, 0(a1)
    bne t0, s5, 3b
.endm

# Puts a request in slot 0 of the relay: length, data, flag, round.
.macro request len, data, flag
    li a1, REQUEST
    sw \len, 0(a1)
    sw \data, 4(a1)
    sw \flag, 8(a1)
    sw s5, 12(a1)
    lw t0, 12(a1)
    addi t0, t0, 0
    li a2, 0x11000
    li a3, 16
    write a1, a2, a3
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
    lw s6, 12(s1)
    lw s7, 16(s1)
    lw s8, 20(s1)
    lw s9, 24(s1)
    li s5, 1
4:  lw t0, CMD_CTRL(s0)
    andi t0, t0, 1
    bnez t0, 4b
    lw t0, 0(s1)
    bnez t0, receive

sending:
    li t1, BLOCK
    add t2, t1, s6
    li t4, 0
    slli t5, s5, 16
5:  xor t6, t5, t4
    sw t6, 0(t1)
    addi t1, t1, 4
    addi t4, t4, 1
    bltu t1, t2, 5b
    lw t6, -4(t1)
    addi t6, t6, 0
    li a1, BLOCK
    li a2, 0x20000
    write a1, a2, s6
    request s6, s7, s8
    until s9
    addi s5, s5, 1
    bgeu s4, s5, sending
    j success

receive:
    until s8
    # The end of the data can land after the flag.
    li s10, 0xFFB94050
    li s11, 3
6:  li a1, WORD
    li a2, 4
    read s10, a1, a2
    fence
    lw t0, 0(a1)
    bnez t0, 6b
    li t0, 0x1000
    add s10, s10, t0
    addi s11, s11, -1
    bnez s11, 6b

    li a1, BLOCK
    read s7, a1, s6
    fence
    li t1, BLOCK
    add t2, t1, s6
    li t4, 0
    slli t5, s5, 16
7:  lw t6, 0(t1)
    xor a4, t5, t4
    bne t6, a4, wrong
    addi t1, t1, 4
    addi t4, t4, 1
    bltu t1, t2, 7b
    # The credit is a flag only request.
    request zero, zero, s9
    addi s5, s5, 1
    bgeu s4, s5, receive

success:
    li t1, 1
    j report
wrong:
    li t1, 2
report:
    fence
    li t0, 0x2A000
    sw t1, 0(t0)
8:  j 8b
