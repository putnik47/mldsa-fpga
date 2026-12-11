// ML-DSA-44, 65 or 87 (MLDSA_LEVEL, app.bin / app_65.bin / app_87.bin) on the Arty A7-35T board: key
// generation, signing and verification over the UART. Sizes below are for ML-DSA-44 (65: pk 1952, sig 3309;
// 87: pk 2592, sig 4627 bytes).
// Protocol (115200 8N1, host side: host/run_board.ps1 and host/sign.ps1). The board prints "READY" and
// waits for one command byte; after each command it prints "READY" again.
//   'K' + 32-byte seed       KeyGen. Keeps the secret key in BRAM, prints "PK <hex>" (1312 bytes).
//   'S' + u32 length + data  Sign the data (pure ML-DSA, empty context, deterministic: rnd = 0) with the
//                            key from 'K'. The data goes to DDR3 first. Prints "SIG <hex>" (2420 bytes).
//   'k'                      KeyGen with the seed from the board's CTR_DRBG (soc/rng_io.h), seeded by the
//                            on-chip entropy source; the seed never leaves the chip. Prints "PK <hex>".
//   's' + u32 length + data  Hedged signing (the FIPS 204 default): rnd is 32 fresh bytes from the DRBG,
//                            so every signature of the same data differs. Otherwise like 'S'.
// The host side of 'k' and 's': host/trng_sign.ps1.
//   'T' + u32 length + file  NIST test: the case file from host/make_cases.py goes to DDR3, every case is
//                            verified, one line per case, then "RESULT: PASS|FAIL <right>/<total>".
//   'W'                      Write test of the secure boot ROM: writes into the ROM, then compares SHAKE256 of
//                            the 24 KB before and after (read by the DMA, past the CPU cache): "ROM unchanged".
// Case file: u32 number of cases, then per case u32 tcId, u32 expected (1 valid / 0 invalid),
//   u32 mlen, pk (1312 B), sig (2420 B), M' (mlen B), each field zero-padded to 4 bytes.
// All lengths are little-endian. Numbers in the replies are cycles of the 100 MHz CPU clock.
#include <stdint.h>
#include "board.h"
#include "../../soc/mldsa_regs.h"
#include "../../soc/fw_mldsa/mldsa.h"
#include "../../soc/shake_io.h"
#include "../../soc/trng_io.h"
#include "../../soc/aes_io.h"

#ifndef UART_DIVIDER
#define UART_DIVIDER 868          // 100 MHz / 115200; the simulation test bench uses a smaller value
#endif
#define MAX_MSG 8448
#define MAX_FILE (16u << 20)      // 16 MB of the 256 MB DDR3

static uint8_t pk[MLDSA_PK_LEN], sk[MLDSA_SK_LEN], sig[MLDSA_SIG_LEN], msg[MAX_MSG];
static int have_key;

static void putdec(uint32_t v)
{
    char b[11];
    int n = 0;
    do { b[n++] = '0' + v % 10; v /= 10; } while (v);
    while (n) uart_putc(b[--n]);
}
static void puthex32(uint32_t v)
{
    uart_puts("0x");
    for (int i = 28; i >= 0; i -= 4) uart_putc("0123456789abcdef"[(v >> i) & 15]);
}
static void puthex_bytes(const uint8_t *p, uint32_t n)
{
    for (uint32_t i = 0; i < n; i++) {
        uart_putc("0123456789abcdef"[p[i] >> 4]);
        uart_putc("0123456789abcdef"[p[i] & 15]);
    }
}
static uint32_t get_u32(void)
{
    uint32_t v = 0;
    for (int i = 0; i < 4; i++) v |= (uint32_t)uart_getc_block() << (8 * i);
    return v;
}
// receive u32 length + data into DDR3 from 0x1000_0000, read it back, print the checksum; returns the length
static uint32_t receive_to_ddr3(void)
{
    uint32_t len = get_u32(), sum = 0, sum_rd = 0;
    if (len > MAX_FILE) { uart_puts("ERROR: too large\r\n"); return 0; }
    for (uint32_t i = 0; i < len; i += 4) {
        uint32_t w = 0;
        for (uint32_t k = 0; k < 4 && i + k < len; k++) w |= (uint32_t)uart_getc_block() << (8 * k);
        DDR3[i >> 2] = w;
        sum += w;
    }
    for (uint32_t i = 0; i < len; i += 4) sum_rd += DDR3[i >> 2];
    uart_puts("GOT "); putdec(len); uart_puts(" bytes, sum "); puthex32(sum);
    uart_puts(sum_rd == sum ? ", DDR3 read back OK\r\n" : ", DDR3 read back MISMATCH\r\n");
    return len;
}
// copy n bytes from DDR3 (byte offset off) to a BRAM buffer
static void ddr_copy(uint8_t *dst, uint32_t off, uint32_t n)
{
    for (uint32_t i = 0; i < n; i += 4) {
        uint32_t w = DDR3[(off + i) >> 2];
        for (uint32_t k = 0; k < 4 && i + k < n; k++) dst[i + k] = w >> (8 * k);
    }
}

// 32 bytes from the board's CTR_DRBG (soc/rng_io.h), seeded by the entropy source; prints an error and
// returns -1 if the entropy source failed a health test while seeding
#define RNG_PERSO "Arty A7-35T ML-DSA board"
#include "../../soc/rng_io.h"
static int entropy32(uint8_t *out)
{
    int e = rng_bytes(out, 32);
    if (e) uart_puts("ERROR: entropy source failed a health test\r\n");
    return e;
}

static void cmd_keygen(int from_trng)
{
    uint8_t seed[32];
    if (from_trng) { if (entropy32(seed)) return; }
    else for (int i = 0; i < 32; i++) seed[i] = uart_getc_block();
    prof_expand = 0;
    uint32_t t0 = cycles();
    mldsa_keygen(seed, pk, sk);
    uint32_t dt = cycles() - t0;
    for (int i = 0; i < 32; i++) seed[i] = 0;
    have_key = 1;
    uart_puts("PK "); puthex_bytes(pk, MLDSA_PK_LEN); uart_puts("\r\n");
    uart_puts("KEYGEN cycles "); putdec(dt); uart_puts(" (ExpandA "); putdec(prof_expand); uart_puts(")\r\n");
}

static void cmd_sign(int hedged)
{
    static const uint8_t pre[2] = {0, 0};                // M' = 0x00 || len(ctx) = 0 || M
    uint8_t rnd[32] = {0};                               // deterministic: rnd = 0
    uint32_t len = receive_to_ddr3();
    if (!have_key) { uart_puts("ERROR: no key, send K first\r\n"); return; }
    if (hedged && entropy32(rnd)) return;
    prof_expand = prof_hash = 0;
    uint32_t t0 = cycles();
    uint32_t att = mldsa_sign(sk, pre, 2, (const uint8_t *)DDR3, len, rnd, sig);
    uint32_t dt = cycles() - t0;
    if (!att) { uart_puts("ERROR: sign gave up\r\n"); return; }
    uart_puts("SIG "); puthex_bytes(sig, MLDSA_SIG_LEN); uart_puts("\r\n");
    uart_puts("SIGN attempts "); putdec(att); uart_puts(", cycles "); putdec(dt);
    uart_puts(" (ExpandA "); putdec(prof_expand); uart_puts(", H(tr||M') "); putdec(prof_hash); uart_puts(")\r\n");
}

static void cmd_test(void)
{
    receive_to_ddr3();
    GPIO = 2;
    uint32_t ncases = DDR3[0], off = 4, right = 0, total_cycles = 0, nvalid_cycles = 0;
    for (uint32_t n = 0; n < ncases; n++) {
        uint32_t tc = DDR3[off >> 2], expect = DDR3[(off + 4) >> 2], mlen = DDR3[(off + 8) >> 2];
        off += 12;
        if (mlen > MAX_MSG) { uart_puts("ERROR: message too long\r\n"); break; }
        // every field starts on a 4-byte boundary (ddr_copy reads words; the ML-DSA-65 signature is 3309 bytes)
        ddr_copy(pk, off, MLDSA_PK_LEN);   off += (MLDSA_PK_LEN + 3) & ~3u;
        ddr_copy(sig, off, MLDSA_SIG_LEN); off += (MLDSA_SIG_LEN + 3) & ~3u;
        ddr_copy(msg, off, mlen);          off += (mlen + 3) & ~3u;

        prof_expand = prof_hash = prof_poly = 0;
        uint32_t t0 = cycles();
        int ok = mldsa_verify(pk, msg, mlen, sig);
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
}

// the boot ROM (board_core.v ROM_WORDS) must not change, whatever the application writes
#define ROM_BYTES 0x6000u
static void cmd_rom_write(void)
{
    uintptr_t a = 0;
    __asm__ volatile ("" : "+r"(a));                     // address 0, hidden from the optimiser
    volatile uint32_t *rom = (volatile uint32_t *)a;
    uint8_t h0[32], h1[32];
    mldsa_shake256((const uint8_t *)rom, ROM_BYTES, h0, 32);
    for (uint32_t i = 0; i < ROM_BYTES / 4; i += 64) rom[i] = 0xDEADBEEFu;   // code, constants, public key
    rom[ROM_BYTES / 4 - 1] = 0;
    mldsa_shake256((const uint8_t *)rom, ROM_BYTES, h1, 32);
    int same = 1;
    for (int i = 0; i < 32; i++) same &= h0[i] == h1[i];
    uart_puts("ROM write test: 97 words written, SHAKE256 of the ROM before "); puthex_bytes(h0, 8);
    uart_puts(", after "); puthex_bytes(h1, 8);
    uart_puts(same ? ": ROM unchanged\r\n" : ": ROM CHANGED\r\n");
}

int main(void)
{
    UART_DIV = UART_DIVIDER;
    GPIO = 1;
    uart_puts(MLDSA_NAME " on Arty A7-35T, " CPU_NAME " + SHAKE / NTT / sampler accelerators, die ");
    uart_put_temp(); uart_puts("\r\n");
    for (;;) {
        uart_puts("READY\r\n");
        uint8_t c = uart_getc_block();
        if (c == 'K') cmd_keygen(0);
        else if (c == 'k') cmd_keygen(1);
        else if (c == 'S') cmd_sign(0);
        else if (c == 's') cmd_sign(1);
        else if (c == 'T') cmd_test();
        else if (c == 'W') cmd_rom_write();
        else { uart_puts("ERROR: unknown command\r\n"); }
    }
}
