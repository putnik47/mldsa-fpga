// ML-KEM on the Arty A7-35T board: KeyGen, Encaps and Decaps over the UART (ML-KEM-768 unless built with
// MLKEM_K=2 or 4). Host side: host/kem_demo.ps1, which checks every result against OpenSSL 3.5.
// Protocol (115200 8N1). The board prints "READY" and waits for one command byte; after each command it
// prints "READY" again. Byte strings in the replies are hex; numbers are cycles of the 100 MHz CPU clock.
//   'G' + d || z (64 bytes)    KeyGen. Keeps the decapsulation key dk in BRAM, prints "EK <hex>".
//   'E' + ek + m (32 bytes)    Encaps with ek (after the modulus check of FIPS 203 section 7.2) and the
//                              message m (from the host's random number generator), prints "CT <hex>" and
//                              "KEY <hex>".
//   'D' + c                    Decaps with the dk from 'G', prints "KEY <hex>". A ciphertext that does
//                              not re-encrypt to itself gives the implicit-rejection key J(z || c).
#include <stdint.h>
#include "board.h"
#include "../../soc/mldsa_regs.h"
#include "../../soc/fw_mlkem/mlkem.h"

#ifndef UART_DIVIDER
#define UART_DIVIDER 868          // 100 MHz / 115200
#endif

static uint8_t ek[MLKEM_EK_LEN], dk[MLKEM_DK_LEN], c[MLKEM_CT_LEN], key[32], seed[64], m[32];
static int have_key;

static void putdec(uint32_t v)
{
    char b[11];
    int n = 0;
    do { b[n++] = '0' + v % 10; v /= 10; } while (v);
    while (n) uart_putc(b[--n]);
}
static void puthex_bytes(const uint8_t *p, uint32_t n)
{
    for (uint32_t i = 0; i < n; i++) {
        uart_putc("0123456789abcdef"[p[i] >> 4]);
        uart_putc("0123456789abcdef"[p[i] & 15]);
    }
}
static void get_bytes(uint8_t *p, uint32_t n) { while (n--) *p++ = uart_getc_block(); }
static void cycles_line(const char *what, uint32_t dt)
{
    uart_puts(what); uart_puts(" cycles "); putdec(dt);
    uart_puts(" = "); putdec(dt / 100); uart_puts(" us (SampleNTT "); putdec(prof_sample);
    uart_puts(", poly unit "); putdec(prof_poly); uart_puts(")\r\n");
}

static void cmd_keygen(void)
{
    get_bytes(seed, 64);
    prof_sample = prof_poly = 0;
    uint32_t t0 = cycles();
    mlkem_keygen(seed, seed + 32, ek, dk);
    uint32_t dt = cycles() - t0;
    for (int i = 0; i < 64; i++) seed[i] = 0;
    have_key = 1;
    uart_puts("EK "); puthex_bytes(ek, MLKEM_EK_LEN); uart_puts("\r\n");
    cycles_line("KEYGEN", dt);
}

static void cmd_encaps(void)
{
    get_bytes(ek, MLKEM_EK_LEN);
    get_bytes(m, 32);
    if (!mlkem_check_ek(ek)) { uart_puts("ERROR: ek fails the modulus check\r\n"); return; }
    prof_sample = prof_poly = 0;
    uint32_t t0 = cycles();
    mlkem_encaps(ek, m, key, c);
    uint32_t dt = cycles() - t0;
    uart_puts("CT "); puthex_bytes(c, MLKEM_CT_LEN); uart_puts("\r\n");
    uart_puts("KEY "); puthex_bytes(key, 32); uart_puts("\r\n");
    cycles_line("ENCAPS", dt);
}

static void cmd_decaps(void)
{
    get_bytes(c, MLKEM_CT_LEN);
    if (!have_key) { uart_puts("ERROR: no key, send G first\r\n"); return; }
    prof_sample = prof_poly = 0;
    uint32_t t0 = cycles();
    mlkem_decaps(dk, c, key);
    uint32_t dt = cycles() - t0;
    uart_puts("KEY "); puthex_bytes(key, 32); uart_puts("\r\n");
    cycles_line("DECAPS", dt);
}

int main(void)
{
    UART_DIV = UART_DIVIDER;
    GPIO = 1;
    uart_puts(MLKEM_NAME " on Arty A7-35T, " CPU_NAME " + SHAKE / NTT / sampler accelerators\r\n");
    for (;;) {
        uart_puts("READY\r\n");
        uint8_t cmd = uart_getc_block();
        GPIO = 2;
        if (cmd == 'G') cmd_keygen();
        else if (cmd == 'E') cmd_encaps();
        else if (cmd == 'D') cmd_decaps();
        else uart_puts("ERROR: unknown command\r\n");
        GPIO = 1;
    }
}
