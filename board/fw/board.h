// Board SoC registers (board_core.v) and UART helpers. VexRiscv: IO addresses have bit 31 set (uncached).
#pragma once
#include <stdint.h>

#define GPIO      (*(volatile uint32_t *)0x82000000u)
#define UART_DIV  (*(volatile uint32_t *)0x82000004u)
#define UART_DAT  (*(volatile uint32_t *)0x82000008u)
#define DDR3      ((volatile uint32_t *)0x10000000u)
#define TEMP      (*(volatile uint32_t *)0x82000010u)   // XADC code of the die temperature (board_core.v)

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

// die temperature in tenths of a degree C: code * 503.975 / 4096 - 273.15 (UG480)
static inline int32_t temp_tenths(void)
{
    uint32_t code = TEMP & 0xFFF;
    int32_t c = (int32_t)((code * 100795u + 4096u) / 8192u) - 27315;    // hundredths
    return (c >= 0 ? c + 5 : c - 5) / 10;
}
static inline void uart_put_temp(void)                 // "45.3 C"
{
    int32_t t = temp_tenths();
    if (t < 0) { uart_putc('-'); t = -t; }
    char b[8];
    int n = 0;
    uint32_t w = t / 10;
    do { b[n++] = '0' + w % 10; w /= 10; } while (w);
    while (n) uart_putc(b[--n]);
    uart_putc('.'); uart_putc('0' + t % 10); uart_puts(" C");
}
