# ttsim refuses a read without the response bit. A card ignores this bit in reads.
.equ READ, 0x0010
.include "host_copy.s"
