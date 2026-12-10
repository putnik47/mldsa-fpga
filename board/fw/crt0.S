# Start-up code for the boot loader (entered by reset) and the application (entered by a jump from the
# boot loader, so sp has to be set here too). Stack top = end of the 128 KB BRAM.
    .section .text.start
    .global _start
_start:
    li   sp, 0x20000
    la   t0, _bss_start
    la   t1, _bss_end
1:  bge  t0, t1, 2f
    sw   zero, 0(t0)
    addi t0, t0, 4
    j    1b
2:  call main
3:  j    3b
