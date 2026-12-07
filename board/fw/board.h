// Board SoC registers (board_core.v) and UART helpers. VexRiscv: IO addresses have bit 31 set (uncached).
#pragma once
#include <stdint.h>

#define GPIO      (*(volatile uint32_t *)0x82000000u)
#define UART_DIV  (*(volatile uint32_t *)0x82000004u)
#define UART_DAT  (*(volatile uint32_t *)0x82000008u)
#define DDR3      ((volatile uint32_t *)0x10000000u)

static inline void uart_putc(char c) { UART_DAT = (uint8_t)c; }   // the bus waits while a byte is sent
static inline void uart_puts(const char *s) { while (*s) uart_putc(*s++); }
static inline int uart_getc(void)                                  // -1 if no byte has arrived
{
    uint32_t v = UART_DAT;
    return v == 0xFFFFFFFFu ? -1 : (int)(v & 0xFF);
}
static inline uint8_t uart_getc_block(void)
{
    int c;
    while ((c = uart_getc()) < 0) ;
    return (uint8_t)c;
}
