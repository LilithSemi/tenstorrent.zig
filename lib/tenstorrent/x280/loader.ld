ENTRY(_start)
PHDRS { text PT_LOAD; }
SECTIONS {
    . = 0x40003F000000;
    .text : { *(.text.start) *(.text*) *(.rodata*) *(.srodata*) } :text
    ASSERT(. <= 0x40003F001000, "the loader is too large")
    /DISCARD/ : { *(.eh_frame*) }
}
