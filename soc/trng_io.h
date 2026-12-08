// On-chip entropy (trng/trng.sv): raw samples of the ring-oscillator source, checked by the SP 800-90B
// health tests in hardware, and conditioned here with SHA3-256 on the SHAKE accelerator (an approved
// vetted conditioning function, SP 800-90B 3.1.5.1.1). Include after mldsa_regs.h and shake_io.h.
//
// Each 32-byte output block is SHA3-256 of TRNG_WORDS fresh raw words. With h bits of min-entropy per raw
// sample (assessed on the board, trng/README.md), 32 * TRNG_WORDS * h must be at least 256 + 64 bits for a
// full-entropy output (SP 800-90B 3.1.5.1.2); the default of 32 words allows h down to 0.32.
#ifndef TRNG_IO_H
#define TRNG_IO_H
#include <stdint.h>

#ifndef TRNG_WORDS
#define TRNG_WORDS 32u
#endif

#define TRNG_CTRL (MLDSA_BASE + 0x200010u)
#define TRNG_STAT (MLDSA_BASE + 0x200014u)
#define TRNG_DATA (MLDSA_BASE + 0x200018u)
#define TRNG_FAIL 6u                    // STAT bits 1 and 2: repetition count, adaptive proportion

static void trng_on(void)
{
    REG(TRNG_CTRL) = 1 | 2;             // enable, restart the health tests
}

static void trng_off(void) { REG(TRNG_CTRL) = 0; }

// one word of 32 raw samples; 0 on success, -1 if a health test has failed (sticky until trng_on)
static int trng_raw(uint32_t *w)
{
    uint32_t s;
    while (!((s = REG(TRNG_STAT)) & 1))
        if (s & TRNG_FAIL) return -1;
    *w = REG(TRNG_DATA);
    return (REG(TRNG_STAT) & TRNG_FAIL) ? -1 : 0;
}

// n bytes of conditioned output; 0 on success, -1 on a health-test failure (out is then cleared)
static int trng_bytes(uint8_t *out, uint32_t n)
{
    static uint32_t raw[TRNG_WORDS];
    while (n) {
        for (uint32_t i = 0; i < TRNG_WORDS; i++)
            if (trng_raw(&raw[i])) {
                for (uint32_t k = 0; k < n; k++) out[k] = 0;
                return -1;
            }
        sh_start(2);                    // SHA3-256
        sh_absorb((const uint8_t *)raw, sizeof raw);
        sh_finish();
        uint32_t m = n < 32 ? n : 32;
        for (uint32_t i = 0; i < m; i++) out[i] = sh_byte();
        out += m;
        n -= m;
    }
    for (uint32_t i = 0; i < TRNG_WORDS; i++) raw[i] = 0;
    return 0;
}
#endif
