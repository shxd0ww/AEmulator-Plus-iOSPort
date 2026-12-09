/* Test boot images are linked flat: the entry stub is first, so the raw binary can be loaded at
 * its link address and executed from the first byte. */
ENTRY(_start)
SECTIONS
{
    . = 0x40008000;
    .text : { *(.text.head) *(.text.boot) *(.text*) *(.rodata*) *(.data*) }
    /DISCARD/ : { *(.comment) *(.note*) *(.ARM.attributes) *(.ARM.exidx*) *(.ARM.extab*) *(.eh_frame*) }
}
