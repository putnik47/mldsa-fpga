/* Secure boot ROM (boot.c): code, constants and the public key in the first 24 KB of the BRAM, which the
   hardware write-protects (board_core.v ROM_WORDS). Its variables (with the 29 KB SLH-DSA signature) are at
   0x12000, above the largest image it accepts (0x6000 + 0xC000), so receiving an image cannot overwrite
   them; the stack is the top 4 KB.
   A write-protected ROM cannot have initialised variables: .data must stay empty. */
OUTPUT_ARCH(riscv)
ENTRY(_start)
MEMORY {
    ROM (rx)  : ORIGIN = 0x00000000, LENGTH = 0x6000
    VARS (rw) : ORIGIN = 0x00012000, LENGTH = 0xD000
}
SECTIONS
{
    .text : { *(.text.start) *(.text*) } > ROM
    .rodata : { *(.rodata*) *(.srodata*) } > ROM
    .data : { *(.data*) *(.sdata*) } > ROM
    .bss (NOLOAD) : { _bss_start = .; *(.bss*) *(.sbss*) *(COMMON) _bss_end = .; } > VARS
    /DISCARD/ : { *(.comment) *(.riscv.attributes) *(.eh_frame*) }
}
ASSERT(SIZEOF(.data) == 0, "the boot ROM is write-protected: no initialised variables")
