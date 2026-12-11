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
//   'g'                        KeyGen with d || z from the board's random bit generator: CTR_DRBG with
//                              AES-256 (soc/aes_io.h), seeded from the on-chip entropy source
//                              (soc/trng_io.h). The seed never leaves the chip. Prints "EK <hex>" like 'G'.
//   'R' + u32 n                n raw bytes of the entropy source (n/4 words, before conditioning) for the
//                              SP 800-90B assessment (host/trng_board.ps1): collected into DDR3 first, so
//                              the samples are consecutive, then "RAW <n> STAT <hex>" and n binary bytes.
// Secure channel (host/channel_demo.ps1): ML-KEM to agree on a key, then AES-256-GCM with it.
//   'X' + c                    Decaps with the dk from 'G' / 'g'; the shared secret becomes the channel key
//                              and is not printed. Prints "CHANNEL".
//   'M' + u32 n + data         Encrypt for the host: IV (12 bytes) from the DRBG, AAD "board to host",
//                              prints "IV <hex>", "CT <hex>", "TAG <hex>".
//   'm' + IV + u32 n + ct + tag  Decrypt from the host (AAD "host to board"): prints "PT <hex>", or
//                              "ERROR: tag mismatch" and nothing of the plaintext.
#include <stdint.h>
#include "board.h"
#include "../../soc/mldsa_regs.h"
#include "../../soc/fw_mlkem/mlkem.h"
#include "../../soc/shake_io.h"
#include "../../soc/trng_io.h"
#include "../../soc/aes_io.h"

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
    uart_puts(" = "); putdec(dt / 100); uart_puts(" us (samplers "); putdec(prof_sample);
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

// ---------------- random bit generator: CTR_DRBG (AES-256) seeded by the entropy source ----------------
#define RNG_PERSO "Arty A7-35T ML-KEM board"
#include "../../soc/rng_io.h"

static int random_bytes(uint8_t *out, uint32_t n)
{
    if (rng_bytes(out, n)) { uart_puts("ERROR: entropy source failed a health test\r\n"); return -1; }
    return 0;
}

static void cmd_keygen_rng(void)
{
    prof_sample = prof_poly = 0;
    uint32_t t0 = cycles();
    int first = !rng_ready;
    if (random_bytes(seed, 64)) return;
    uint32_t t1 = cycles();
    mlkem_keygen(seed, seed + 32, ek, dk);
    uint32_t dt = cycles() - t1;
    for (int i = 0; i < 64; i++) seed[i] = 0;
    have_key = 1;
    uart_puts("EK "); puthex_bytes(ek, MLKEM_EK_LEN); uart_puts("\r\n");
    uart_puts("SEED cycles "); putdec(t1 - t0);
    uart_puts(first ? " (64 bytes from CTR_DRBG, including its instantiation from the entropy source)\r\n"
                    : " (64 bytes from CTR_DRBG)\r\n");
    cycles_line("KEYGEN", dt);
}

// ---------------- secure channel: ML-KEM shared secret as the AES-256-GCM key ----------------
static uint8_t chan_key[32];
static int have_chan;
static uint8_t msg[4096] __attribute__((aligned(4))), iv[12], tag[16];
static const uint8_t aad_out[] = "board to host", aad_in[] = "host to board";

static uint32_t get_u32(void)
{
    uint32_t n = 0;
    for (int i = 0; i < 4; i++) n |= (uint32_t)uart_getc_block() << (8 * i);
    return n;
}

static void cmd_channel(void)
{
    get_bytes(c, MLKEM_CT_LEN);
    if (!have_key) { uart_puts("ERROR: no key, send G or g first\r\n"); return; }
    mlkem_decaps(dk, c, chan_key);
    have_chan = 1;
    uart_puts("CHANNEL\r\n");
}

static void cmd_seal(void)
{
    uint32_t n = get_u32();
    if (n > sizeof msg) { uart_puts("ERROR: length\r\n"); return; }
    get_bytes(msg, n);
    if (!have_chan) { uart_puts("ERROR: no channel, send X first\r\n"); return; }
    if (random_bytes(iv, 12)) return;
    uint32_t t0 = cycles();
    aes_gcm(1, chan_key, iv, 12, aad_out, sizeof aad_out - 1, msg, n, msg, tag, 16);
    uint32_t dt = cycles() - t0;
    uart_puts("IV "); puthex_bytes(iv, 12); uart_puts("\r\nCT "); puthex_bytes(msg, n);
    uart_puts("\r\nTAG "); puthex_bytes(tag, 16); uart_puts("\r\n");
    uart_puts("GCM cycles "); putdec(dt); uart_puts("\r\n");
}

static void cmd_open(void)
{
    get_bytes(iv, 12);
    uint32_t n = get_u32();
    if (n > sizeof msg) { uart_puts("ERROR: length\r\n"); return; }
    get_bytes(msg, n);
    get_bytes(tag, 16);
    if (!have_chan) { uart_puts("ERROR: no channel, send X first\r\n"); return; }
    uint32_t t0 = cycles();
    int r = aes_gcm(0, chan_key, iv, 12, aad_in, sizeof aad_in - 1, msg, n, msg, tag, 16);
    uint32_t dt = cycles() - t0;
    if (r) { uart_puts("ERROR: tag mismatch\r\n"); return; }
    uart_puts("PT "); puthex_bytes(msg, n); uart_puts("\r\n");
    uart_puts("GCM cycles "); putdec(dt); uart_puts("\r\n");
}

static void cmd_raw(void)
{
    uint32_t n = 0;
    for (int i = 0; i < 4; i++) n |= (uint32_t)uart_getc_block() << (8 * i);
    if (n == 0 || n > (8u << 20) || (n & 3)) { uart_puts("ERROR: length\r\n"); return; }
    uart_puts("TEMP "); uart_put_temp(); uart_puts("\r\n");     // die temperature at the collection
    trng_on();
    uint32_t w, stat = 0;
    for (uint32_t i = 0; i < n / 4; i++) {
        if (trng_raw(&w)) { stat = REG(TRNG_STAT); w = 0; }
        DDR3[i] = w;
    }
    stat |= REG(TRNG_STAT) & TRNG_FAIL;
    trng_off();
    uart_puts("RAW "); putdec(n); uart_puts(" STAT "); puthex_bytes((const uint8_t *)&stat, 1); uart_puts("\r\n");
    for (uint32_t i = 0; i < n / 4; i++) {
        w = DDR3[i];
        for (int k = 0; k < 4; k++) uart_putc((char)(w >> (8 * k)));
    }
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
    uart_puts(MLKEM_NAME " on Arty A7-35T, " CPU_NAME " + SHAKE / NTT / sampler accelerators, die ");
    uart_put_temp(); uart_puts("\r\n");
    for (;;) {
        uart_puts("READY\r\n");
        uint8_t cmd = uart_getc_block();
        GPIO = 2;
        if (cmd == 'G') cmd_keygen();
        else if (cmd == 'E') cmd_encaps();
        else if (cmd == 'D') cmd_decaps();
        else if (cmd == 'g') cmd_keygen_rng();
        else if (cmd == 'R') cmd_raw();
        else if (cmd == 'X') cmd_channel();
        else if (cmd == 'M') cmd_seal();
        else if (cmd == 'm') cmd_open();
        else uart_puts("ERROR: unknown command\r\n");
        GPIO = 1;
    }
}
