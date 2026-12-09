/* Application: loaded over UART by the boot loader to 0x100 and started with a jump.
   0x0100-0xF7FF program and data, 0xF800-0xFFFF stack (2 KB, grows down from 0x10000; the deepest call
   chain, ML-DSA signing, needs about 1.5 KB by gcc -fstack-usage). */
OUTPUT_ARCH(riscv)
ENTRY(_start)
MEMORY { RAM (rwx) : ORIGIN = 0x00000100, LENGTH = 0xF700 }
SECTIONS
{
    .text : { *(.text.start) *(.text*) } > RAM
    .rodata : { *(.rodata*) *(.srodata*) } > RAM
    .data : { *(.data*) *(.sdata*) } > RAM
    .bss (NOLOAD) : { _bss_start = .; *(.bss*) *(.sbss*) *(COMMON) _bss_end = .; } > RAM
    _end = .;
    /DISCARD/ : { *(.comment) *(.riscv.attributes) *(.eh_frame*) }
}
