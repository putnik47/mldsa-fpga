// ML-DSA-44 (FIPS 204) KeyGen_internal, Sign_internal and Verify_internal (Algorithms 6, 7, 8) on PicoRV32
// with the SHAKE, polynomial and sampler accelerators. The CPU does encoding and decoding, the small
// samplers (SampleInBall, ExpandS, ExpandMask), rounding, hints and additions; the accelerators do all
// hashing, the rejection sampling of A and all NTT / inverse NTT / pointwise products.
// Shared by the simulation firmware (main.c) and the board firmware (board/fw/main.c).
#include <stdint.h>
#include "../mldsa_regs.h"
#include "../shake_io.h"
#include "mldsa44.h"

// 1: ExpandA coefficients come from the rej_sampler block straight into poly RAM B
// 0: the CPU does the rejection sampling and copies the polynomial (first version, for comparison)
#ifndef HW_SAMPLER
#define HW_SAMPLER 1
#endif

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

void *memset(void *d, int c, unsigned n) { uint8_t *p = d; while (n--) *p++ = c; return d; }
void *memcpy(void *d, const void *s, unsigned n) { uint8_t *p = d; const uint8_t *q = s; while (n--) *p++ = *q++; return d; }

// ---------------- polynomial accelerator ----------------
// Polynomials move by DMA (accel_dma.sv, ML-DSA mode: one coefficient per word) when they are in the RAM;
// the CPU copies through the coefficient window otherwise (DDR3 on the board).
static void poly_write(int ram, const uint32_t *p)
{
    if (sh_dma_ok((const uint8_t *)p)) {
        dma_run(p, DMA_DSA | DMA_MEM2POLY | (ram == RAM_B ? DMA_RAM_B : 0));
        return;
    }
    REG(POLY_SEL) = ram;
    for (int i = 0; i < 256; i++) POLY_COEF[i] = p[i];
}
static void poly_read(int ram, uint32_t *p)               // the CPU reads p next
{
    if (ram == RAM_A && sh_dma_ok((const uint8_t *)p)) {
        dma_run(p, DMA_DSA | DMA_POLY2MEM);
        dcache_invalidate();
        return;
    }
    REG(POLY_SEL) = ram;
    for (int i = 0; i < 256; i++) p[i] = POLY_COEF[i];
}
static void poly_run(int op)
{
    REG(POLY_CTRL) = 0x100 | op;
    while (!(REG(POLY_CTRL) & 2)) ;
}

// ---------------- SHAKE accelerator: soc/shake_io.h (long blocks by DMA) ----------------

// ---------------- helpers ----------------
static inline uint32_t addq(uint32_t a, uint32_t b) { uint32_t s = a + b; return s >= Q ? s - Q : s; }

// acc += RAM A mod q
static void poly_acc(uint32_t *acc)
{
    if (sh_dma_ok((const uint8_t *)acc)) {
        dma_run(acc, DMA_DSA | DMA_POLYADD);
        return;
    }
    REG(POLY_SEL) = RAM_A;
    for (int k = 0; k < 256; k++) acc[k] = addq(acc[k], POLY_COEF[k]);
}
static inline uint32_t subq(uint32_t a, uint32_t b) { return a >= b ? a - b : a + Q - b; }

// nb bits (nb <= 25) at bit position pos, little-endian bit order (FIPS 204 BitsToBytes)
static uint32_t getbits(const uint8_t *p, uint32_t pos, int nb)
{
    const uint8_t *b = p + (pos >> 3);
    uint32_t w = b[0] | (uint32_t)b[1] << 8 | (uint32_t)b[2] << 16 | (uint32_t)b[3] << 24;
    return (w >> (pos & 7)) & ((1u << nb) - 1);
}

// Decompose (Algorithm 36) for gamma2 = (q - 1) / 88: r = r1 * 2 gamma2 + r0, returns r1, r in [0, q).
// r1 = round(r / 2 gamma2) by a multiply and shifts instead of a division (as in the Dilithium reference
// code); r1 = 44 becomes 0, and r0 is moved into (-q/2, q/2], which gives the r0 - 1 of the corner case
// r - r0 = q - 1. Checked against Algorithm 36 with % and / for every r in [0, q).
static inline uint32_t decompose(uint32_t r, int32_t *r0p)
{
    int32_t r1 = (int32_t)(r + 127) >> 7;
    r1 = (r1 * 11275 + (1 << 23)) >> 24;
    r1 ^= ((43 - r1) >> 31) & r1;
    int32_t r0 = (int32_t)r - r1 * 2 * GAMMA2;
    r0 -= (((int32_t)(Q - 1) / 2 - r0) >> 31) & (int32_t)Q;
    *r0p = r0;
    return (uint32_t)r1;
}
static inline uint32_t high_bits(uint32_t r) { int32_t r0; return decompose(r, &r0); }

// w1Encode of one polynomial: 6 bits per coefficient, four coefficients in three bytes
static void w1_pack(uint8_t *out, const uint32_t *v)
{
    for (int k = 0; k < 256; k += 4, out += 3) {
        out[0] = v[k] | v[k + 1] << 6;
        out[1] = v[k + 1] >> 2 | v[k + 2] << 4;
        out[2] = v[k + 2] >> 4 | v[k + 3] << 2;
    }
}

// UseHint (Algorithm 40); r in [0, q)
static uint32_t use_hint(int h, uint32_t r)
{
    int32_t r0;
    uint32_t r1 = decompose(r, &r0);
    if (!h) return r1;
    if (r0 > 0) return r1 == 43 ? 0 : r1 + 1;
    return r1 == 0 ? 43 : r1 - 1;
}

// RejNTTPoly (Algorithm 30): one entry of A in the NTT domain from SHAKE128(rho || s || r)
static void shake128_seed(const uint8_t *rho, int s, int r)
{
    uint8_t seed[34];
    memcpy(seed, rho, 32);
    seed[32] = s;
    seed[33] = r;
    sh_start(SHAKE128);
    sh_absorb(seed, 34);
    sh_finish();
}
#if HW_SAMPLER
// hardware: the sampler writes A[r][s] to poly RAM B
static void rej_ntt_poly_hw(const uint8_t *rho, int s, int r)
{
    shake128_seed(rho, s, r);
    REG(SAMPLER_CTRL) = 1;
    while (REG(SAMPLER_CTRL) & 1) ;
}
#endif
#if !HW_SAMPLER
// software: the CPU reads SHAKE128 byte by byte
static void rej_ntt_poly(const uint8_t *rho, int s, int r, uint32_t *a)
{
    shake128_seed(rho, s, r);
    for (int j = 0; j < 256; ) {
        uint32_t b0 = sh_byte(), b1 = sh_byte(), b2 = sh_byte();
        uint32_t z = (b2 & 0x7F) << 16 | b1 << 8 | b0;
        if (z < Q) a[j++] = z;
    }
}
#endif

// SampleInBall (Algorithm 29): c with TAU coefficients +-1 from SHAKE256(c~)
static void sample_in_ball(const uint8_t *ct, uint32_t *c)
{
    memset(c, 0, 256 * 4);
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
        c[i] = c[j];
        c[j] = neg ? Q - 1 : 1;
    }
}

// ---------------- Verify_internal (Algorithm 8) ----------------
static uint32_t zhat[LL][256], chat[256], acc[256], tmp[256];   // also used by KeyGen and Sign
static uint8_t  hint[KK][256], w1e[KK * 192], tr[64], mu[64], ct2[CT_LEN];

uint32_t prof_expand, prof_hash, prof_poly;   // cycles: ExpandA, H(pk) and H(tr||M'), A*z products

int mldsa44_verify(const uint8_t *pk, const uint8_t *msg, uint32_t mlen, const uint8_t *sig)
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

    // c = SampleInBall(c~), then NTT(c)
    sample_in_ball(ct, tmp);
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
#if HW_SAMPLER
            rej_ntt_poly_hw(rho, j, i);
            uint32_t tp = cycles();
            prof_expand += tp - te;
#else
            rej_ntt_poly(rho, j, i, tmp);
            uint32_t tp = cycles();
            prof_expand += tp - te;
            poly_write(RAM_B, tmp);
#endif
            poly_write(RAM_A, zhat[j]);
            poly_run(OP_PWM);
            poly_acc(acc);                                     // acc += A[i][j] * zhat[j]
            prof_poly += cycles() - tp;
        }
        poly_write(RAM_A, acc);
        poly_run(OP_INTT);
        poly_read(RAM_A, acc);

        // w1 = UseHint(h, w'_approx), packed 6 bits per coefficient (w1Encode)
        for (int k = 0; k < 256; k++) acc[k] = use_hint(hint[i][k], acc[k]);
        w1_pack(w1e + 192 * i, acc);
    }

    // c~' = H(mu || w1Encode(w1), lambda/4) and compare
    sh_start(SHAKE256); sh_absorb(mu, 64); sh_absorb(w1e, sizeof w1e); sh_finish(); sh_read(ct2, CT_LEN);
    for (int i = 0; i < CT_LEN; i++)
        if (ct2[i] != ct[i]) return 0;
    return 1;
}

const int mldsa_hw_sampler = HW_SAMPLER;

// ---------------- KeyGen and Sign ----------------
#define SK_LEN  2560
#define S_OFF   128                     // s1 in sk, then s2, then t0
#define T0_OFF  (S_OFF + (LL + KK) * 96)

static uint32_t s1h[LL][256], s2h[KK][256], t0h[KK][256], yv[LL][256], wv[KK][256];
uint32_t prof_attempts;

static inline int32_t center(uint32_t a) { return a > (Q - 1) / 2 ? (int32_t)a - (int32_t)Q : (int32_t)a; }
static inline uint32_t modq(int32_t x) { return x < 0 ? (uint32_t)(x + (int32_t)Q) : (uint32_t)x; }
static inline uint32_t absv(int32_t x) { return x < 0 ? -x : x; }

// OR nb bits (nb <= 25) into a zeroed buffer at bit position pos
static void putbits(uint8_t *p, uint32_t pos, uint32_t v, int nb)
{
    uint8_t *b = p + (pos >> 3);
    uint32_t x = v << (pos & 7);
    for (uint32_t i = 0; i < (((pos & 7) + nb + 7) >> 3); i++) b[i] |= x >> (8 * i);
}


static void ntt_of(const uint32_t *in, uint32_t *out)
{
    poly_write(RAM_A, in);
    poly_run(OP_NTT);
    poly_read(RAM_A, out);
}
// out = INTT(a_hat * b_hat): the product stays in the accelerator for the inverse NTT
static void mul_intt(const uint32_t *a_hat, const uint32_t *b_hat, uint32_t *out)
{
    poly_write(RAM_A, a_hat);
    poly_write(RAM_B, b_hat);
    poly_run(OP_PWM);
    poly_run(OP_INTT);
    poly_read(RAM_A, out);
}
// A[r][s] into poly RAM B
static void a_to_ram_b(const uint8_t *rho, int s, int r)
{
#if HW_SAMPLER
    rej_ntt_poly_hw(rho, s, r);
#else
    rej_ntt_poly(rho, s, r, acc);
    poly_write(RAM_B, acc);
#endif
}
// out[i] = INTT(sum_j A[i][j] * v_hat[j]); A is generated on the fly
static void a_times(const uint8_t *rho, uint32_t v_hat[LL][256], uint32_t out[KK][256])
{
    for (int i = 0; i < KK; i++) {
        memset(out[i], 0, 256 * 4);
        for (int j = 0; j < LL; j++) {
            uint32_t te = cycles();
            a_to_ram_b(rho, j, i);
            prof_expand += cycles() - te;
            poly_write(RAM_A, v_hat[j]);
            poly_run(OP_PWM);
            poly_acc(out[i]);                                  // out[i] += A[i][j] * v_hat[j]
        }
        poly_write(RAM_A, out[i]);
        poly_run(OP_INTT);
        poly_read(RAM_A, out[i]);
    }
}

// RejBoundedPoly (Algorithm 31), eta = 2: coefficients in [-2, 2] mod q from SHAKE256(rho' || r)
static void rej_bounded_poly(const uint8_t *rho_p, uint32_t r, uint32_t *a)
{
    uint8_t seed[66];
    memcpy(seed, rho_p, 64);
    seed[64] = r;
    seed[65] = r >> 8;
    sh_start(SHAKE256); sh_absorb(seed, 66); sh_finish();
    for (int j = 0; j < 256; ) {
        uint32_t z = sh_byte(), b0 = z & 15, b1 = z >> 4;
        if (b0 < 15) a[j++] = modq(2 - (int32_t)(b0 % 5));
        if (b1 < 15 && j < 256) a[j++] = modq(2 - (int32_t)(b1 % 5));
    }
}

// one polynomial of ExpandMask (Algorithm 34): y = gamma1 - 18-bit value from SHAKE256(rho'' || kappa)
static void expand_mask_poly(const uint8_t *rho_pp, uint32_t kappa, uint32_t *y)
{
    uint8_t seed[66], buf[Z_BYTES];
    memcpy(seed, rho_pp, 64);
    seed[64] = kappa;
    seed[65] = kappa >> 8;
    sh_start(SHAKE256); sh_absorb(seed, 66); sh_finish(); sh_read(buf, Z_BYTES);
    const uint8_t *b = buf;
    for (int k = 0; k < 256; k += 4, b += 9) {          // BitUnpack, four 18-bit values in nine bytes
        uint32_t t0 = (b[0] | (uint32_t)b[1] << 8 | (uint32_t)b[2] << 16) & 0x3FFFF;
        uint32_t t1 = (b[2] >> 2 | (uint32_t)b[3] << 6 | (uint32_t)b[4] << 14) & 0x3FFFF;
        uint32_t t2 = (b[4] >> 4 | (uint32_t)b[5] << 4 | (uint32_t)b[6] << 12) & 0x3FFFF;
        uint32_t t3 = (b[6] >> 6 | (uint32_t)b[7] << 2 | (uint32_t)b[8] << 10);
        y[k]     = modq(GAMMA1 - (int32_t)t0);
        y[k + 1] = modq(GAMMA1 - (int32_t)t1);
        y[k + 2] = modq(GAMMA1 - (int32_t)t2);
        y[k + 3] = modq(GAMMA1 - (int32_t)t3);
    }
}

// ML-DSA.KeyGen_internal (Algorithm 6)
void mldsa44_keygen(const uint8_t *xi, uint8_t *pk, uint8_t *sk)
{
    uint8_t seed[128], kl[2] = {KK, LL};
    sh_start(SHAKE256); sh_absorb(xi, 32); sh_absorb(kl, 2); sh_finish(); sh_read(seed, 128);
    const uint8_t *rho = seed, *rho_p = seed + 32, *key = seed + 96;

    memset(sk, 0, SK_LEN);
    memset(pk, 0, PK_LEN);
    for (int j = 0; j < LL; j++) {                       // s1: pack 2 - c in 3 bits, keep NTT(s1)
        rej_bounded_poly(rho_p, j, tmp);
        for (int k = 0; k < 256; k++) putbits(sk + S_OFF + 96 * j, 3 * k, 2 - center(tmp[k]), 3);
        ntt_of(tmp, zhat[j]);
    }
    for (int i = 0; i < KK; i++) {                       // s2
        rej_bounded_poly(rho_p, LL + i, wv[i]);
        for (int k = 0; k < 256; k++) putbits(sk + S_OFF + 96 * (LL + i), 3 * k, 2 - center(wv[i][k]), 3);
    }
    a_times(rho, zhat, yv);                              // t = A * s1 + s2 (yv holds A * s1)
    for (int i = 0; i < KK; i++)
        for (int k = 0; k < 256; k++) {
            uint32_t t = addq(yv[i][k], wv[i][k]);
            int32_t r0 = t & 0x1FFF;                     // Power2Round (Algorithm 35)
            if (r0 > 4096) r0 -= 8192;
            putbits(pk + 32 + 320 * i, 10 * k, (t - r0) >> D, 10);
            putbits(sk + T0_OFF + 416 * i, 13 * k, 4096 - r0, 13);
        }
    memcpy(pk, rho, 32);
    memcpy(sk, rho, 32);
    memcpy(sk + 32, key, 32);
    sh_start(SHAKE256); sh_absorb(pk, PK_LEN); sh_finish(); sh_read(sk + 64, 64);   // tr = H(pk)
}

// Sign profile: cycles per phase, summed over all attempts (SP_* in mldsa44.h). The time since the last mark
// goes to phase n; reading the counter costs a few cycles.
uint32_t prof_sign[SP_N];
static uint32_t sp_t;
#define SP_MARK(n) do { uint32_t t_ = cycles(); prof_sign[n] += t_ - sp_t; sp_t = t_; } while (0)

// ML-DSA.Sign_internal (Algorithm 7) with M' = pre || msg; returns the number of attempts
uint32_t mldsa44_sign(const uint8_t *sk, const uint8_t *pre, uint32_t prelen, const uint8_t *msg, uint32_t mlen,
                      const uint8_t *rnd, uint8_t *sig)
{
    const uint8_t *rho = sk, *key = sk + 32, *trp = sk + 64;
    uint8_t rho_pp[64];

    memset(prof_sign, 0, sizeof prof_sign);
    sp_t = cycles();
    for (int j = 0; j < LL; j++) {                       // NTT(s1), NTT(s2), NTT(t0)
        for (int k = 0; k < 256; k++) tmp[k] = modq(2 - (int32_t)getbits(sk + S_OFF + 96 * j, 3 * k, 3));
        ntt_of(tmp, s1h[j]);
    }
    for (int i = 0; i < KK; i++) {
        for (int k = 0; k < 256; k++) tmp[k] = modq(2 - (int32_t)getbits(sk + S_OFF + 96 * (LL + i), 3 * k, 3));
        ntt_of(tmp, s2h[i]);
        for (int k = 0; k < 256; k++) tmp[k] = modq(4096 - (int32_t)getbits(sk + T0_OFF + 416 * i, 13 * k, 13));
        ntt_of(tmp, t0h[i]);
    }
    uint32_t th = cycles();
    sh_start(SHAKE256); sh_absorb(trp, 64); sh_absorb(pre, prelen); sh_absorb(msg, mlen); sh_finish(); sh_read(mu, 64);
    prof_hash += cycles() - th;
    sh_start(SHAKE256); sh_absorb(key, 32); sh_absorb(rnd, 32); sh_absorb(mu, 64); sh_finish(); sh_read(rho_pp, 64);
    SP_MARK(SP_SETUP);

    uint8_t *ct = sig, *zp = sig + CT_LEN, *hp = sig + CT_LEN + LL * Z_BYTES;
    for (uint32_t kappa = 0, attempt = 1; kappa < 0x10000; kappa += LL, attempt++) {
        prof_attempts = attempt;
        for (int j = 0; j < LL; j++) {                   // y = ExpandMask(rho'', kappa), w = A * NTT(y)
            expand_mask_poly(rho_pp, kappa + j, yv[j]);
            SP_MARK(SP_MASK);
            ntt_of(yv[j], zhat[j]);
            SP_MARK(SP_NTT_Y);
        }
        a_times(rho, zhat, wv);
        SP_MARK(SP_AY);

        for (int i = 0; i < KK; i++) {                   // c~ = H(mu || w1Encode(HighBits(w)))
            for (int k = 0; k < 256; k++) tmp[k] = high_bits(wv[i][k]);
            w1_pack(w1e + 192 * i, tmp);
        }
        SP_MARK(SP_W1);
        sh_start(SHAKE256); sh_absorb(mu, 64); sh_absorb(w1e, sizeof w1e); sh_finish(); sh_read(ct, CT_LEN);
        SP_MARK(SP_HC);
        sample_in_ball(ct, tmp);
        ntt_of(tmp, chat);
        SP_MARK(SP_C);

        int ok = 1;                                      // z = y + c*s1, ||z|| < gamma1 - beta
        memset(zp + LL * Z_BYTES, 0, OMEGA + KK);
        for (int j = 0; j < LL && ok; j++) {
            mul_intt(chat, s1h[j], tmp);
            SP_MARK(SP_CPOLY);
            for (int k = 0; k < 256; k++) {              // tmp = gamma1 - z, in (beta, 2 gamma1 - beta)
                int32_t z = center(addq(yv[j][k], tmp[k]));
                if (absv(z) >= GAMMA1 - BETA) { ok = 0; break; }
                tmp[k] = GAMMA1 - z;
            }
            if (ok) {                                    // BitPack, four 18-bit values in nine bytes
                uint8_t *b = zp + Z_BYTES * j;
                for (int k = 0; k < 256; k += 4, b += 9) {
                    uint32_t t0 = tmp[k], t1 = tmp[k + 1], t2 = tmp[k + 2], t3 = tmp[k + 3];
                    b[0] = t0;       b[1] = t0 >> 8;  b[2] = t0 >> 16 | t1 << 2;
                    b[3] = t1 >> 6;  b[4] = t1 >> 14 | t2 << 4;  b[5] = t2 >> 4;
                    b[6] = t2 >> 12 | t3 << 6;  b[7] = t3 >> 2;  b[8] = t3 >> 10;
                }
            }
            SP_MARK(SP_Z);
        }
        for (int i = 0; i < KK && ok; i++) {             // r0 = LowBits(w - c*s2), ||r0|| < gamma2 - beta
            mul_intt(chat, s2h[i], tmp);
            SP_MARK(SP_CPOLY);
            for (int k = 0; k < 256; k++) {
                int32_t r0;
                wv[i][k] = subq(wv[i][k], tmp[k]);
                decompose(wv[i][k], &r0);
                if (absv(r0) >= GAMMA2 - BETA) { ok = 0; break; }
            }
            SP_MARK(SP_R0);
        }
        uint32_t nh = 0;                                 // h = MakeHint(-c*t0, w - c*s2 + c*t0)
        for (int i = 0; i < KK && ok; i++) {
            mul_intt(chat, t0h[i], tmp);
            SP_MARK(SP_CPOLY);
            for (int k = 0; k < 256; k++) {
                if (absv(center(tmp[k])) >= GAMMA2) { ok = 0; break; }
                hint[i][k] = high_bits(addq(wv[i][k], tmp[k])) != high_bits(wv[i][k]);
                nh += hint[i][k];
            }
            SP_MARK(SP_HINT);
        }
        if (!ok || nh > OMEGA) continue;

        uint32_t idx = 0;                                // HintBitPack (Algorithm 20)
        for (int i = 0; i < KK; i++) {
            for (int k = 0; k < 256; k++)
                if (hint[i][k]) hp[idx++] = k;
            hp[OMEGA + i] = idx;
        }
        SP_MARK(SP_HINT);
        return attempt;
    }
    return 0;
}

// SHAKE256(data, outlen) on the accelerator, for checks in the test firmware
void mldsa_shake256(const uint8_t *data, uint32_t n, uint8_t *out, uint32_t outlen)
{
    sh_start(SHAKE256); sh_absorb(data, n); sh_finish(); sh_read(out, outlen);
}
