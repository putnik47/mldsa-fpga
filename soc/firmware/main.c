// Firmware for PicoRV32: drives the SHAKE and polynomial accelerators and checks results
// against test vectors generated in Python (vectors.h).
#include <stdint.h>
#include "vectors.h"

#define REG(a)      (*(volatile uint32_t *)(a))
#define CON         0x10000000u
#define POLY_CTRL   0x20000000u
#define POLY_SEL    0x20000004u
#define POLY_COEF   ((volatile uint32_t *)0x20001000u)
#define SHAKE_CTRL  0x30000000u
#define SHAKE_IN_LO 0x30000004u
#define SHAKE_IN_HI 0x30000008u
#define SHAKE_PUSH  0x3000000Cu
#define SHAKE_STAT  0x30000010u
#define SHAKE_OUT_LO 0x30000014u
#define SHAKE_OUT_HI 0x30000018u
#define SHAKE_POP   0x3000001Cu

enum { OP_NTT = 0, OP_INTT = 1, OP_PWM = 2 };
enum { RAM_A = 0, RAM_B = 1 };

static void putch(char c) { REG(CON) = (uint8_t)c; }
static void puts_(const char *s) { while (*s) putch(*s++); }

static void putdec(uint32_t v)
{
    char buf[11];
    int n = 0;
    do { buf[n++] = '0' + v % 10; v /= 10; } while (v);
    while (n) putch(buf[--n]);
}

static inline uint32_t cycles(void)
{
    uint32_t c;
    __asm__ volatile ("rdcycle %0" : "=r"(c));
    return c;
}

// ---------------- polynomial accelerator ----------------
static void poly_write(int ram, const uint32_t *p)
{
    REG(POLY_SEL) = ram;
    for (int i = 0; i < 256; i++) POLY_COEF[i] = p[i];
}

static void poly_read(int ram, uint32_t *p)
{
    REG(POLY_SEL) = ram;
    for (int i = 0; i < 256; i++) p[i] = POLY_COEF[i];
}

static void poly_run(int op)
{
    REG(POLY_CTRL) = 0x100 | op;
    while (!(REG(POLY_CTRL) & 2)) ;          // wait for the sticky done bit
}

// ---------------- SHAKE accelerator ----------------
static void shake(int mode, const uint8_t *msg, uint32_t len, uint8_t *out, uint32_t outlen)
{
    REG(SHAKE_CTRL) = 1 | (mode << 1);
    uint32_t pos = 0;
    do {
        uint32_t n = len - pos > 8 ? 8 : len - pos;
        uint32_t lo = 0, hi = 0;
        for (uint32_t i = 0; i < n; i++) {
            if (i < 4) lo |= (uint32_t)msg[pos + i] << (8 * i);
            else       hi |= (uint32_t)msg[pos + i] << (8 * (i - 4));
        }
        pos += n;
        while (!(REG(SHAKE_STAT) & 1)) ;      // in_ready
        REG(SHAKE_IN_LO) = lo;
        REG(SHAKE_IN_HI) = hi;
        REG(SHAKE_PUSH) = n | ((pos == len) << 8);
    } while (pos < len);

    for (uint32_t o = 0; o < outlen; o += 8) {
        while (!(REG(SHAKE_STAT) & 2)) ;      // out_valid
        uint32_t lo = REG(SHAKE_OUT_LO), hi = REG(SHAKE_OUT_HI);
        REG(SHAKE_POP) = 1;
        for (uint32_t i = 0; i < 8 && o + i < outlen; i++)
            out[o + i] = (i < 4) ? lo >> (8 * i) : hi >> (8 * (i - 4));
    }
}

static int check_bytes(const char *name, const uint8_t *got, const uint8_t *exp, uint32_t n)
{
    for (uint32_t i = 0; i < n; i++)
        if (got[i] != exp[i]) {
            puts_(name); puts_(": FAIL at byte "); putdec(i); putch('\n');
            return 1;
        }
    puts_(name); puts_(": PASS\n");
    return 0;
}

static uint32_t tmp[256];
static uint8_t  hbuf[64];

int main(void)
{
    int fails = 0;
    puts_("PicoRV32 + ML-DSA accelerators\n");

    // SHAKE
    shake(0, SHAKE128_MSG, sizeof SHAKE128_MSG, hbuf, sizeof SHAKE128_OUT);
    fails += check_bytes("SHAKE128(\"abc\")", hbuf, SHAKE128_OUT, sizeof SHAKE128_OUT);
    shake(1, SHAKE256_MSG, sizeof SHAKE256_MSG, hbuf, sizeof SHAKE256_OUT);
    fails += check_bytes("SHAKE256(200 bytes)", hbuf, SHAKE256_OUT, sizeof SHAKE256_OUT);

    // polynomial product c = a * b in Z_q[X]/(X^256 + 1)
    uint32_t t0 = cycles();
    poly_write(RAM_A, POLY_B);
    poly_run(OP_NTT);
    poly_read(RAM_A, tmp);                 // NTT(b) -> RAM B
    poly_write(RAM_B, tmp);
    poly_write(RAM_A, POLY_A);
    poly_run(OP_NTT);
    poly_run(OP_PWM);
    poly_run(OP_INTT);
    poly_read(RAM_A, tmp);
    uint32_t t1 = cycles();

    int bad = 0;
    for (int i = 0; i < 256; i++)
        if (tmp[i] != POLY_C[i]) bad++;
    puts_("poly mul a*b: ");
    puts_(bad ? "FAIL, wrong coefficients: " : "PASS");
    if (bad) putdec(bad);
    puts_(", cycles incl. data transfer: ");
    putdec(t1 - t0);
    putch('\n');
    fails += bad != 0;

    puts_(fails ? "RESULT: FAIL\n" : "RESULT: PASS\n");
    return fails;
}

// The compiler may emit calls to these for array initialisation or copying.
void *memset(void *d, int c, unsigned n) { uint8_t *p = d; while (n--) *p++ = c; return d; }
void *memcpy(void *d, const void *s, unsigned n) { uint8_t *p = d; const uint8_t *q = s; while (n--) *p++ = *q++; return d; }
