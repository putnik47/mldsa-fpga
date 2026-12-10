/* Application: loaded over UART by the secure boot ROM (boot.c) to 0x6000 and started with a jump once its
   signature has been verified. 0x6000-0x1EFFF program and data, 0x1F000-0x1FFFF stack (4 KB, grows down from 0x20000; the deepest call
   chain, ML-DSA signing, needs about 1.5 KB by gcc -fstack-usage). */
OUTPUT_ARCH(riscv)
ENTRY(_start)
MEMORY { RAM (rwx) : ORIGIN = 0x00006000, LENGTH = 0x19000 }
SECTIONS
{
    .text : { *(.text.start) *(.text*) } > RAM
    .rodata : { *(.rodata*) *(.srodata*) } > RAM
    .data : { *(.data*) *(.sdata*) } > RAM
    .bss (NOLOAD) : { _bss_start = .; *(.bss*) *(.sbss*) *(COMMON) _bss_end = .; } > RAM
    _end = .;
    /DISCARD/ : { *(.comment) *(.riscv.attributes) *(.eh_frame*) }
}
