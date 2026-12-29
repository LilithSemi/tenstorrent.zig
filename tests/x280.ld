ENTRY(_start)
PHDRS { text PT_LOAD; }
SECTIONS {
    . = 0x40003F010000;
    .text : { *(.text.start) *(.text*) *(.rodata*) *(.srodata*) } :text
    /DISCARD/ : { *(.eh_frame*) }
}
