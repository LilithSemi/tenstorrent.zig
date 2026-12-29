ENTRY(_start)
PHDRS { text PT_LOAD; }
SECTIONS {
    . = 0x1000;
    .text : { *(.text*) } :text
}
