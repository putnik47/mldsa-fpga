// Reset entry: stack at the top of RAM, clear .bss, run main, report its return value as exit code.
    .section .text.start
    .global _start
_start:
    la   sp, _stack_top
    la   t0, _bss_start
    la   t1, _bss_end
1:  bgeu t0, t1, 2f
    sw   zero, 0(t0)
    addi t0, t0, 4
    j    1b
2:  call main
#ifdef CPU_VEX
    li   t0, 0x90000010              // exit register, uncached IO on VexRiscv
#else
    li   t0, 0x10000010
#endif
    sw   a0, 0(t0)
3:  j    3b
