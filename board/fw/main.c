// ML-DSA-44 Verify on the Arty A7-35T board.
// Protocol over UART (115200 8N1, host side: host/run_board.ps1):
//   board: "READY"
//   host:  4-byte little-endian length L, then L bytes = the case file made by host/make_cases.py
//   board: "GOT <L> bytes, sum <32-bit word sum>"; the case file is stored in DDR3 from 0x1000_0000
//   board: one line per case, then "RESULT: PASS|FAIL <right>/<total>"
// Case file: u32 number of cases, then per case u32 tcId, u32 expected (1 valid / 0 invalid),
//   u32 mlen, pk (1312 B), sig (2420 B), M' (mlen B), zero padding to 4 bytes.
// Each case is copied from DDR3 to a BRAM buffer before Verify, so the timing does not depend on the cache.
#include <stdint.h>
#include "board.h"
#include "../../soc/mldsa_regs.h"
#include "../../soc/fw_verify/mldsa_verify.h"

#ifndef UART_DIVIDER
#define UART_DIVIDER 868          // 100 MHz / 115200; the simulation test bench uses a smaller value
#endif
#define MAX_MSG 8448
#define MAX_FILE (16u << 20)      // 16 MB of the 256 MB DDR3

static uint8_t pk[MLDSA44_PK_LEN], sig[MLDSA44_SIG_LEN], msg[MAX_MSG];

static void putdec(uint32_t v)
{
    char b[11];
    int n = 0;
    do { b[n++] = '0' + v % 10; v /= 10; } while (v);
    while (n) uart_putc(b[--n]);
}
static void puthex(uint32_t v)
{
    uart_puts("0x");
    for (int i = 28; i >= 0; i -= 4) uart_putc("0123456789abcdef"[(v >> i) & 15]);
}
static uint32_t get_u32(void)
{
    uint32_t v = 0;
    for (int i = 0; i < 4; i++) v |= (uint32_t)uart_getc_block() << (8 * i);
    return v;
}
// copy n bytes from DDR3 (byte offset off) to a BRAM buffer
static void ddr_copy(uint8_t *dst, uint32_t off, uint32_t n)
{
    for (uint32_t i = 0; i < n; i += 4) {
        uint32_t w = DDR3[(off + i) >> 2];
        for (uint32_t k = 0; k < 4 && i + k < n; k++) dst[i + k] = w >> (8 * k);
    }
}

int main(void)
{
    UART_DIV = UART_DIVIDER;
    GPIO = 1;
    uart_puts("ML-DSA-44 Verify on Arty A7-35T, PicoRV32 + SHAKE / NTT / sampler accelerators\r\nREADY\r\n");

    uint32_t len = get_u32(), sum = 0;
    if (len > MAX_FILE) { uart_puts("ERROR: file too large\r\n"); for (;;) ; }
    for (uint32_t i = 0; i < len; i += 4) {
        uint32_t w = 0;
        for (uint32_t k = 0; k < 4 && i + k < len; k++) w |= (uint32_t)uart_getc_block() << (8 * k);
        DDR3[i >> 2] = w;
        sum += w;
    }
    // read the whole file back from DDR3 for the checksum, so a DDR3 error shows up here
    uint32_t sum_rd = 0;
    for (uint32_t i = 0; i < len; i += 4) sum_rd += DDR3[i >> 2];
    uart_puts("GOT "); putdec(len); uart_puts(" bytes, sum "); puthex(sum);
    uart_puts(sum_rd == sum ? ", DDR3 read back OK\r\n" : ", DDR3 read back MISMATCH\r\n");
    GPIO = 2;

    uint32_t ncases = DDR3[0], off = 4, right = 0, total_cycles = 0, nvalid_cycles = 0;
    for (uint32_t n = 0; n < ncases; n++) {
        uint32_t tc = DDR3[off >> 2], expect = DDR3[(off + 4) >> 2], mlen = DDR3[(off + 8) >> 2];
        off += 12;
        if (mlen > MAX_MSG) { uart_puts("ERROR: message too long\r\n"); break; }
        ddr_copy(pk, off, MLDSA44_PK_LEN);   off += MLDSA44_PK_LEN;
        ddr_copy(sig, off, MLDSA44_SIG_LEN); off += MLDSA44_SIG_LEN;
        ddr_copy(msg, off, mlen);            off += (mlen + 3) & ~3u;

        prof_expand = prof_hash = prof_poly = 0;
        uint32_t t0 = cycles();
        int ok = mldsa44_verify(pk, msg, mlen, sig);
        uint32_t dt = cycles() - t0;
        int pass = ok == (int)expect;
        right += pass;
        if (ok) { total_cycles += dt; nvalid_cycles++; }

        uart_puts("tcId "); putdec(tc);
        uart_puts(ok ? ": accepted" : ": rejected");
        uart_puts(pass ? " (expected)" : " (WRONG)");
        uart_puts(", cycles "); putdec(dt);
        if (prof_expand) {
            uart_puts(" (ExpandA "); putdec(prof_expand);
            uart_puts(", H(pk)+H(tr||M') "); putdec(prof_hash);
            uart_puts(", A*z "); putdec(prof_poly); uart_putc(')');
        }
        uart_puts("\r\n");
        GPIO = 4 | (n & 1);
    }
    if (nvalid_cycles) {
        uart_puts("valid signatures: average "); putdec(total_cycles / nvalid_cycles);
        uart_puts(" cycles = "); putdec(total_cycles / nvalid_cycles / 100); uart_puts(" us at 100 MHz\r\n");
    }
    uart_puts(right == ncases ? "RESULT: PASS " : "RESULT: FAIL ");
    putdec(right); uart_putc('/'); putdec(ncases); uart_puts("\r\n");
    GPIO = right == ncases ? 0xF : 0x8;
    for (;;) ;
}
