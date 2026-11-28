// ML-DSA-44 Verify (FIPS 204, Algorithm 8) on PicoRV32 with the SHAKE and polynomial accelerators.
// The CPU does decoding, sampling, hints and additions; the accelerators do all hashing and all
// NTT / inverse NTT / pointwise products. Test cases come from the NIST ACVP sigVer vectors (vectors.h).
#include <stdint.h>
#include "vectors.h"

#define REG(a)       (*(volatile uint32_t *)(a))
#define CON          0x10000000u
#define POLY_CTRL    0x20000000u
#define POLY_SEL     0x20000004u
#define POLY_COEF    ((volatile uint32_t *)0x20001000u)
#define SHAKE_CTRL   0x30000000u
#define SHAKE_IN_LO  0x30000004u
#define SHAKE_IN_HI  0x30000008u
#define SHAKE_PUSH   0x3000000Cu
#define SHAKE_STAT   0x30000010u
#define SHAKE_OUT_LO 0x30000014u
#define SHAKE_OUT_HI 0x30000018u
#define SHAKE_POP    0x3000001Cu

enum { OP_NTT = 0, OP_INTT = 1, OP_PWM = 2 };
enum { RAM_A = 0, RAM_B = 1 };
enum { SHAKE128 = 0, SHAKE256 = 1 };

// ML-DSA-44 parameters
#define Q       8380417u
#define D       13
#define TAU     39
#define GAMMA1  (1 << 17)
#define GAMMA2  95232
#define BETA    78
#define OMEGA   80
#define KK      4
#define LL      4
#define CT_LEN  32
#define PK_LEN  1312
#define Z_BYTES 576

// ---------------- console ----------------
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

void *memset(void *d, int c, unsigned n) { uint8_t *p = d; while (n--) *p++ = c; return d; }
void *memcpy(void *d, const void *s, unsigned n) { uint8_t *p = d; const uint8_t *q = s; while (n--) *p++ = *q++; return d; }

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
    while (!(REG(POLY_CTRL) & 2)) ;
}

// ---------------- SHAKE accelerator, streaming ----------------
// Input is pushed in 8-byte words; a full word is only pushed when more data follows,
// so that the final word (0..8 bytes) can carry the 'last' flag.
static uint8_t  sh_in[8], sh_out[8];
static uint32_t sh_in_n, sh_out_pos;

static void sh_start(int mode)
{
    REG(SHAKE_CTRL) = 1 | (mode << 1);
    sh_in_n = 0;
    sh_out_pos = 8;
}
static void sh_push(int last)
{
    uint32_t lo = 0, hi = 0;
    for (uint32_t i = 0; i < sh_in_n; i++) {
        if (i < 4) lo |= (uint32_t)sh_in[i] << (8 * i);
        else       hi |= (uint32_t)sh_in[i] << (8 * (i - 4));
    }
    while (!(REG(SHAKE_STAT) & 1)) ;
    REG(SHAKE_IN_LO) = lo;
    REG(SHAKE_IN_HI) = hi;
    REG(SHAKE_PUSH) = sh_in_n | (last << 8);
    sh_in_n = 0;
}
static void sh_absorb(const uint8_t *p, uint32_t n)
{
    while (n--) {
        if (sh_in_n == 8) sh_push(0);
        sh_in[sh_in_n++] = *p++;
    }
}
static void sh_finish(void) { sh_push(1); }
static uint8_t sh_byte(void)
{
    if (sh_out_pos == 8) {
        while (!(REG(SHAKE_STAT) & 2)) ;
        uint32_t lo = REG(SHAKE_OUT_LO), hi = REG(SHAKE_OUT_HI);
        REG(SHAKE_POP) = 1;
        for (int i = 0; i < 4; i++) { sh_out[i] = lo >> (8 * i); sh_out[i + 4] = hi >> (8 * i); }
        sh_out_pos = 0;
    }
    return sh_out[sh_out_pos++];
}
static void sh_read(uint8_t *o, uint32_t n) { while (n--) *o++ = sh_byte(); }

// ---------------- helpers ----------------
static inline uint32_t addq(uint32_t a, uint32_t b) { uint32_t s = a + b; return s >= Q ? s - Q : s; }
static inline uint32_t subq(uint32_t a, uint32_t b) { return a >= b ? a - b : a + Q - b; }

// nb bits (nb <= 25) at bit position pos, little-endian bit order (FIPS 204 BitsToBytes)
static uint32_t getbits(const uint8_t *p, uint32_t pos, int nb)
{
    const uint8_t *b = p + (pos >> 3);
    uint32_t w = b[0] | (uint32_t)b[1] << 8 | (uint32_t)b[2] << 16 | (uint32_t)b[3] << 24;
    return (w >> (pos & 7)) & ((1u << nb) - 1);
}

// UseHint (Algorithm 40) with Decompose (Algorithm 36); r in [0, q)
static uint32_t use_hint(int h, uint32_t r)
{
    int32_t r0 = r % (2 * GAMMA2);
    if (r0 > GAMMA2) r0 -= 2 * GAMMA2;
    uint32_t r1;
    if ((int32_t)r - r0 == (int32_t)(Q - 1)) { r1 = 0; r0 -= 1; }
    else r1 = ((int32_t)r - r0) / (2 * GAMMA2);
    if (!h) return r1;
    if (r0 > 0) return r1 == 43 ? 0 : r1 + 1;
    return r1 == 0 ? 43 : r1 - 1;
}

// RejNTTPoly (Algorithm 30): one entry of A in the NTT domain from SHAKE128(rho || s || r)
static void rej_ntt_poly(const uint8_t *rho, int s, int r, uint32_t *a)
{
    uint8_t seed[34];
    memcpy(seed, rho, 32);
    seed[32] = s;
    seed[33] = r;
    sh_start(SHAKE128);
    sh_absorb(seed, 34);
    sh_finish();
    for (int j = 0; j < 256; ) {
        uint32_t b0 = sh_byte(), b1 = sh_byte(), b2 = sh_byte();
        uint32_t z = (b2 & 0x7F) << 16 | b1 << 8 | b0;
        if (z < Q) a[j++] = z;
    }
}

// ---------------- Verify_internal (Algorithm 8) ----------------
static uint32_t zhat[LL][256], chat[256], acc[256], tmp[256];
static uint8_t  hint[KK][256], w1e[KK * 192], tr[64], mu[64], ct2[CT_LEN];

static uint32_t prof_expand, prof_hash, prof_poly;   // cycles: ExpandA, H(pk) and H(tr||M'), A*z products

static int verify(const uint8_t *pk, const uint8_t *msg, uint32_t mlen, const uint8_t *sig)
{
    const uint8_t *rho = pk, *t1p = pk + 32;
    const uint8_t *ct = sig, *zp = sig + CT_LEN, *hp = sig + CT_LEN + LL * Z_BYTES;

    // HintBitUnpack (Algorithm 21): malformed hints reject the signature
    memset(hint, 0, sizeof hint);
    uint32_t idx = 0;
    for (int i = 0; i < KK; i++) {
        uint32_t lim = hp[OMEGA + i], first = idx;
        if (lim < idx || lim > OMEGA) return 0;
        for (; idx < lim; idx++) {
            if (idx > first && hp[idx - 1] >= hp[idx]) return 0;
            hint[i][hp[idx]] = 1;
        }
    }
    for (; idx < OMEGA; idx++)
        if (hp[idx]) return 0;

    // z: unpack, norm check ||z|| < gamma1 - beta, NTT
    for (int j = 0; j < LL; j++) {
        for (int k = 0; k < 256; k++) {
            int32_t z = GAMMA1 - (int32_t)getbits(zp + Z_BYTES * j, 18 * k, 18);
            if (z >= GAMMA1 - BETA || z <= -(GAMMA1 - BETA)) return 0;
            tmp[k] = z < 0 ? (uint32_t)(z + (int32_t)Q) : (uint32_t)z;
        }
        poly_write(RAM_A, tmp);
        poly_run(OP_NTT);
        poly_read(RAM_A, zhat[j]);
    }

    // tr = H(pk, 64), mu = H(tr || M', 64)
    uint32_t th = cycles();
    sh_start(SHAKE256); sh_absorb(pk, PK_LEN); sh_finish(); sh_read(tr, 64);
    sh_start(SHAKE256); sh_absorb(tr, 64); sh_absorb(msg, mlen); sh_finish(); sh_read(mu, 64);
    prof_hash += cycles() - th;

    // c = SampleInBall(c~) (Algorithm 29), then NTT(c)
    memset(tmp, 0, sizeof tmp);
    sh_start(SHAKE256); sh_absorb(ct, CT_LEN); sh_finish();
    uint8_t s8[8];
    sh_read(s8, 8);
    uint32_t s_lo = s8[0] | s8[1] << 8 | s8[2] << 16 | (uint32_t)s8[3] << 24;
    uint32_t s_hi = s8[4] | s8[5] << 8 | s8[6] << 16 | (uint32_t)s8[7] << 24;
    for (uint32_t i = 256 - TAU; i < 256; i++) {
        uint32_t j;
        do j = sh_byte(); while (j > i);
        uint32_t bit = i + TAU - 256;
        uint32_t neg = (bit < 32 ? s_lo >> bit : s_hi >> (bit - 32)) & 1;
        tmp[i] = tmp[j];
        tmp[j] = neg ? Q - 1 : 1;
    }
    poly_write(RAM_A, tmp);
    poly_run(OP_NTT);
    poly_read(RAM_A, chat);

    // w'_approx = INTT(A*NTT(z) - NTT(c)*NTT(t1 * 2^d)), row by row; A is generated on the fly
    memset(w1e, 0, sizeof w1e);
    for (int i = 0; i < KK; i++) {
        for (int k = 0; k < 256; k++)
            tmp[k] = getbits(t1p + 320 * i, 10 * k, 10) << D;      // < q, no reduction needed
        poly_write(RAM_A, tmp);
        poly_run(OP_NTT);
        poly_write(RAM_B, chat);
        poly_run(OP_PWM);
        poly_read(RAM_A, acc);
        for (int k = 0; k < 256; k++) acc[k] = subq(0, acc[k]);    // acc = -c*t1*2^d

        for (int j = 0; j < LL; j++) {
            uint32_t te = cycles();
            rej_ntt_poly(rho, j, i, tmp);
            uint32_t tp = cycles();
            prof_expand += tp - te;
            poly_write(RAM_B, tmp);
            poly_write(RAM_A, zhat[j]);
            poly_run(OP_PWM);
            poly_read(RAM_A, tmp);
            prof_poly += cycles() - tp;
            for (int k = 0; k < 256; k++) acc[k] = addq(acc[k], tmp[k]);
        }
        poly_write(RAM_A, acc);
        poly_run(OP_INTT);
        poly_read(RAM_A, acc);

        // w1 = UseHint(h, w'_approx), packed 6 bits per coefficient (w1Encode)
        for (int k = 0; k < 256; k++) {
            uint32_t v = use_hint(hint[i][k], acc[k]), pos = 192 * 8 * i + 6 * k;
            w1e[pos >> 3] |= v << (pos & 7);
            if ((pos & 7) > 2) w1e[(pos >> 3) + 1] |= v >> (8 - (pos & 7));
        }
    }

    // c~' = H(mu || w1Encode(w1), lambda/4) and compare
    sh_start(SHAKE256); sh_absorb(mu, 64); sh_absorb(w1e, sizeof w1e); sh_finish(); sh_read(ct2, CT_LEN);
    for (int i = 0; i < CT_LEN; i++)
        if (ct2[i] != ct[i]) return 0;
    return 1;
}

int main(void)
{
    int fails = 0;
    puts_("ML-DSA-44 Verify on PicoRV32, NIST ACVP sigVer cases\n");
    for (int n = 0; n < NCASES; n++) {
        const struct vcase *c = &CASES[n];
        prof_expand = prof_hash = prof_poly = 0;
        uint32_t t0 = cycles();
        int ok = verify(c->pk, c->msg, c->mlen, c->sig);
        uint32_t t1 = cycles();
        int pass = ok == (int)c->expect;
        fails += !pass;
        puts_("tcId "); putdec(c->tc);
        puts_(ok ? ": accepted" : ": rejected");
        puts_(pass ? " (expected)" : " (WRONG)");
        puts_(", cycles "); putdec(t1 - t0);
        if (prof_expand) {
            puts_(" (ExpandA "); putdec(prof_expand);
            puts_(", H(pk)+H(tr||M') "); putdec(prof_hash);
            puts_(", A*z products "); putdec(prof_poly); putch(')');
        }
        putch('\n');
    }
    puts_(fails ? "RESULT: FAIL\n" : "RESULT: PASS\n");
    return fails;
}
