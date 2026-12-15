/* USER_BASE (the link address) is prepended by build.zig, per program. */
ENTRY(_start)
SECTIONS {
    . = USER_BASE;
    .text   : { *(.text .text.*) }
    . = ALIGN(4096);
    .rodata : { *(.rodata .rodata.*) }
    . = ALIGN(4096);
    .data   : { *(.data .data.*) *(.data.rel.ro*) }
    /* A driver program's descriptor (src/drivers/driver.zig), a section
       of its own the kernel finds by name: here, with the data, even
       when the program has none (as an orphan it would land in the
       read-only data's last page, which the data's page then overlaps). */
    .myos_driver : { KEEP(*(.myos_driver)) }
    .bss    : { *(.bss .bss.*) *(COMMON) }
    /DISCARD/ : { *(.eh_frame*) *(.note .note.*) }
}