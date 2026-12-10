/* 256 KB RAM at address 0 (the test SoC; six SLH-DSA-SHAKE-256s signatures of 29 792 bytes): code, data, stack at the top */
MEMORY { RAM (rwx) : ORIGIN = 0x00000000, LENGTH = 256K }
SECTIONS
{
    .text : { *(.text.start) *(.text*) *(.rodata*) *(.srodata*) } > RAM
    .data : { *(.data*) *(.sdata*) } > RAM
    .bss  : { . = ALIGN(4); _bss_start = .; *(.bss*) *(.sbss*) *(COMMON) . = ALIGN(4); _bss_end = .; } > RAM
    _stack_top = ORIGIN(RAM) + LENGTH(RAM);
}
