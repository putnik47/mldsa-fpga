// UART boot loader, the only program in the bitstream (from github.com/putnik47/arty35t-picorv32).
// After reset it prints BOOT, reads a 2-byte little-endian length and that many bytes, stores them
// from 0x100 on and jumps there. A new application needs no new bitstream.
#include "board.h"

#define APP_ADDR 0x100u
typedef void (*entry_fn)(void);

int main(void)
{
    uart_puts("BOOT\r\n");
    unsigned lo = uart_getc_block();
    unsigned hi = uart_getc_block();
    unsigned len = lo | (hi << 8);
    volatile uint8_t *dst = (volatile uint8_t *)APP_ADDR;
    for (unsigned i = 0; i < len; i++) dst[i] = uart_getc_block();
    uart_puts("RUN\r\n");
    __asm__ volatile (".word 0x0000100F" ::: "memory");    // fence.i: the I-cache must not hold old code
    ((entry_fn)APP_ADDR)();
    for (;;) ;
}
