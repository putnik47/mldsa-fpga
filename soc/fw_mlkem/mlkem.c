// ML-KEM (FIPS 203) KeyGen_internal, Encaps_internal and Decaps_internal (Algorithms 16, 17, 18) on
// PicoRV32 or VexRiscv with the SHAKE / SHA3, kem_poly and kem_sampler accelerators and their DMA. The accelerators do all hashing
// (G, H, J, PRF, XOF), SampleNTT and every NTT, inverse NTT and BaseCaseMultiply; the CPU does the CBD
// sampling, compression, encoding and the additions.
// Matrix-vector products run column by column: the vector polynomial of column j is loaded into kem_poly
// RAM B once, and each matrix entry is sampled straight into RAM A and multiplied there.
#include <stdint.h>
#include "../mldsa_regs.h"
#include "mlkem.h"

#define K    MLKEM_K
#define ETA1 MLKEM_ETA1
#define ETA2 MLKEM_ETA2
#define DU   MLKEM_DU
#define DV   MLKEM_DV
#define Q    3329u
#define N    256

enum { OP_NTT = 0, OP_INTT = 1, OP_BCM = 2 };
enum { RAM_A = 0, RAM_B = 1 };
enum { SHAKE128 = 0, SHAKE256 = 1, SHA3_256 = 2, SHA3_512 = 3 };

typedef uint16_t poly[N] __attribute__((aligned(4)));   // word-aligned for the DMA

uint32_t prof_sample, prof_poly;

void *memset(void *d, int c, unsigned n) { uint8_t *p = d; while (n--) *p++ = c; return d; }
void *memcpy(void *d, const void *s, unsigned n) { uint8_t *p = d; const uint8_t *q = s; while (n--) *p++ = *q++; return d; }

// ---------------- kem_poly accelerator ----------------
// Polynomials move by DMA (accel_dma.sv), two coefficients per word.
static void kp_write(int ram, const uint16_t *p)
{
    dma_run(p, DMA_MEM2POLY | (ram == RAM_B ? DMA_RAM_B : 0));
}
static void kp_read(uint16_t *p)                       // RAM A; the CPU reads p next
{
    dma_run(p, DMA_POLY2MEM);
    dcache_invalidate();
}
static void kp_run(int op)
{
    REG(KPOLY_CTRL) = 0x100 | op;
    while (!(REG(KPOLY_CTRL) & 2)) ;
}

// ---------------- SHAKE / SHA3 accelerator, streaming ----------------
// Input is pushed in 8-byte words; a full word is only pushed when more data follows,
// so that the final word (0..8 bytes) can carry the 'last' flag.
static uint8_t  sh_in[8], sh_out[8];
static uint32_t sh_in_n, sh_out_pos, sh_done;

static void sh_start(int mode)
{
    REG(SHAKE_CTRL) = 1 | (mode << 1);
    sh_in_n = 0;
    sh_out_pos = 8;
    sh_done = 0;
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
static inline uint32_t ld32(const uint8_t *p)          // little-endian load, any alignment
{
    if (((uintptr_t)p & 3) == 0) return *(const uint32_t *)p;
    return p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}
static void sh_absorb(const uint8_t *p, uint32_t n)
{
    while (n) {
        if (sh_in_n == 8) sh_push(0);
        if (sh_in_n == 0 && n > 8) {                    // whole word straight from memory (more data follows)
            uint32_t lo = ld32(p), hi = ld32(p + 4);
            while (!(REG(SHAKE_STAT) & 1)) ;
            REG(SHAKE_IN_LO) = lo;
            REG(SHAKE_IN_HI) = hi;
            REG(SHAKE_PUSH) = 8;
            p += 8;
            n -= 8;
            continue;
        }
        sh_in[sh_in_n++] = *p++;
        n--;
    }
}
static void sh_finish(void) { if (!sh_done) sh_push(1); }

// Long word-aligned input goes to SHAKE by DMA; 'final' = nothing follows, so the DMA ends the message.
// Otherwise 1..8 bytes stay for the CPU path, which pushes a full word only when more data follows.
static void sh_absorb_seg(const uint8_t *p, uint32_t n, int final)
{
    if (sh_in_n == 0 && ((uintptr_t)p & 3) == 0 && n >= 64) {
        uint32_t m = final ? n : (n - 1) & ~7u;
        dma_run(p, DMA_MEM2SHAKE | (final ? DMA_LAST : 0) | (m << 16));
        if (final) { sh_done = 1; return; }
        p += m;
        n -= m;
    }
    sh_absorb(p, n);
}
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
static void sh_read(uint8_t *o, uint32_t n)
{
    while (n && sh_out_pos != 8) { *o++ = sh_byte(); n--; }
    for (; n >= 8; n -= 8, o += 8) {                    // whole output words straight to memory
        while (!(REG(SHAKE_STAT) & 2)) ;
        uint32_t lo = REG(SHAKE_OUT_LO), hi = REG(SHAKE_OUT_HI);
        REG(SHAKE_POP) = 1;
        if (((uintptr_t)o & 3) == 0) {
            ((uint32_t *)o)[0] = lo;
            ((uint32_t *)o)[1] = hi;
        } else {
            for (int i = 0; i < 4; i++) { o[i] = lo >> (8 * i); o[i + 4] = hi >> (8 * i); }
        }
    }
    while (n--) *o++ = sh_byte();
}

// hash of a || b with the given mode, outn bytes of output
static void hash2(int mode, const uint8_t *a, uint32_t an, const uint8_t *b, uint32_t bn, uint8_t *out, uint32_t outn)
{
    sh_start(mode);
    sh_absorb_seg(a, an, bn == 0);
    if (bn) sh_absorb_seg(b, bn, 1);
    sh_finish();
    sh_read(out, outn);
}

void mlkem_shake256(const uint8_t *data, uint32_t n, uint8_t *out, uint32_t outlen)
{
    hash2(SHAKE256, data, n, 0, 0, out, outlen);
}

// ---------------- sampling (section 4.2.2) ----------------
// SampleNTT(rho || a || b) straight into kem_poly RAM A (Algorithm 7, sampler in hardware)
static void sample_ntt(const uint8_t *rho, int a, int b)
{
    uint32_t t0 = cycles();
    uint8_t ij[2] = { (uint8_t)a, (uint8_t)b };
    hash2(SHAKE128, rho, 32, ij, 2, 0, 0);
    REG(KSMP_CTRL) = 1;
    while (REG(KSMP_CTRL) & 1) ;
    prof_sample += cycles() - t0;
}

// SamplePolyCBD_eta(PRF_eta(s, b)) (Algorithm 8, section 4.1)
// Bit-sliced: coefficient i takes 2 eta bits, x = sum of the low eta bits, y = sum of the high eta bits.
// Adding the shifted word masked to every eta-th bit sums each eta-bit field in place, so a 32-bit word
// gives 8 coefficients (eta = 2) and 24 bits give 4 (eta = 3).
static inline uint16_t cbd_coef(uint32_t x, uint32_t y)
{
    int32_t v = (int32_t)x - (int32_t)y;                   // -eta .. eta
    return (uint16_t)(v + (int32_t)(Q & (uint32_t)(v >> 31)));
}
static void sample_cbd(int eta, const uint8_t *s, int b, uint16_t *f)
{
    uint32_t buf[(64 * 3 + 4) / 4];                       // word-aligned for the fast paths
    uint8_t *bytes = (uint8_t *)buf;
    uint8_t bb = (uint8_t)b;
    hash2(SHAKE256, s, 32, &bb, 1, bytes, 64 * eta);
    if (eta == 2) {
        for (int w = 0; w < 32; w++, f += 8) {
            uint32_t v = buf[w];
            uint32_t t = (v & 0x55555555u) + ((v >> 1) & 0x55555555u);   // 2-bit fields: x, y, x, y ...
            for (int j = 0; j < 8; j++, t >>= 4) f[j] = cbd_coef(t & 3, (t >> 2) & 3);
        }
    } else {                                               // eta = 3
        for (int w = 0; w < 64; w++, f += 4) {
            const uint8_t *p = bytes + 3 * w;
            uint32_t v = p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16;
            uint32_t t = (v & 0x249249u) + ((v >> 1) & 0x249249u) + ((v >> 2) & 0x249249u);
            for (int j = 0; j < 4; j++, t >>= 6) f[j] = cbd_coef(t & 7, (t >> 3) & 7);
        }
    }
}

// ---------------- conversion and compression (section 4.2.1) ----------------
static inline uint16_t addq(uint32_t a, uint32_t b) { uint32_t s = a + b; return s >= Q ? s - Q : s; }
static inline uint16_t subq(uint32_t a, uint32_t b) { return a >= b ? a - b : a + Q - b; }

// Compress_d(x) = round(2^d x / q) mod 2^d = floor((2^(d+1) x + q) / 2q) mod 2^d. The division by
// 2q = 6658 is a multiply-high: floor(n / 6658) = floor(n * 0x275F6ED1 / 2^42), exact for every x < q
// and d in {1, 4, 5, 10, 11} (checked exhaustively on the host).
static inline __attribute__((always_inline)) uint16_t compress(int d, uint32_t x)
{
    uint32_t n = (x << (d + 1)) + Q;
    return (uint32_t)(((uint64_t)n * 0x275F6ED1u) >> 42) & ((1u << d) - 1);
}
static inline __attribute__((always_inline)) uint16_t decompress(int d, uint32_t y) { return (Q * y + (1u << (d - 1))) >> d; }

// ByteEncode_d (Algorithm 5); f must already be < 2^d (or < q for d = 12).
// always_inline: every call passes a constant d, so the compiler specialises the bit loop.
static inline __attribute__((always_inline)) void byte_encode(int d, const uint16_t *f, uint8_t *out)
{
    if (d == 12) {                                         // 2 coefficients -> 3 bytes
        for (int i = 0; i < N; i += 2, out += 3) {
            uint32_t v = f[i] | (uint32_t)f[i + 1] << 12;
            out[0] = v; out[1] = v >> 8; out[2] = v >> 16;
        }
        return;
    }
    uint32_t acc = 0;
    int nb = 0;
    for (int i = 0; i < N; i++) {
        acc |= (uint32_t)f[i] << nb;
        nb += d;
        while (nb >= 8) { *out++ = acc; acc >>= 8; nb -= 8; }
    }
}

// ByteDecode_d (Algorithm 6); for d = 12 the values are reduced mod q
static inline __attribute__((always_inline)) void byte_decode(int d, const uint8_t *in, uint16_t *f)
{
    if (d == 12) {                                         // 3 bytes -> 2 coefficients
        for (int i = 0; i < N; i += 2, in += 3) {
            uint32_t v = in[0] | (uint32_t)in[1] << 8 | (uint32_t)in[2] << 16;
            uint32_t a = v & 0xFFF, b = v >> 12;
            f[i]     = a >= Q ? a - Q : a;
            f[i + 1] = b >= Q ? b - Q : b;
        }
        return;
    }
    uint32_t acc = 0;
    int nb = 0;
    for (int i = 0; i < N; i++) {
        while (nb < d) { acc |= (uint32_t)*in++ << nb; nb += 8; }
        uint32_t v = acc & ((1u << d) - 1);
        acc >>= d;
        nb -= d;
        f[i] = (d == 12 && v >= Q) ? v - Q : v;
    }
}

// ---------------- polynomial unit helpers ----------------
static void ntt_poly(uint16_t *p)                       // p = NTT(p)
{
    uint32_t t0 = cycles();
    kp_write(RAM_A, p);
    kp_run(OP_NTT);
    kp_read(p);
    prof_poly += cycles() - t0;
}

static void intt_poly(uint16_t *p)                      // p = NTT^-1(p)
{
    uint32_t t0 = cycles();
    kp_write(RAM_A, p);
    kp_run(OP_INTT);
    kp_read(p);
    prof_poly += cycles() - t0;
}

// acc += RAM A x RAM B, both already loaded
static void bcm_acc(uint16_t *acc)
{
    uint32_t t0 = cycles();
    kp_run(OP_BCM);
    dma_run(acc, DMA_POLYADD);                         // acc += RAM A mod q, in memory
    prof_poly += cycles() - t0;
}

// ---------------- K-PKE (section 5) ----------------
static poly s_hat[K], t_hat[K], y_hat[K], u_acc[K], tmp, v_acc;

static void pke_keygen(const uint8_t *d, uint8_t *ek, uint8_t *dk_pke)    // Algorithm 13
{
    uint8_t in[33], g[64];
    memcpy(in, d, 32);
    in[32] = K;
    hash2(SHA3_512, in, 33, 0, 0, g, 64);                // (rho, sigma) = G(d || k)
    const uint8_t *rho = g, *sigma = g + 32;
    for (int i = 0; i < K; i++) { sample_cbd(ETA1, sigma, i, s_hat[i]); ntt_poly(s_hat[i]); }
    for (int i = 0; i < K; i++) { sample_cbd(ETA1, sigma, K + i, t_hat[i]); ntt_poly(t_hat[i]); }   // t_hat = e_hat + ...
    for (int j = 0; j < K; j++) {
        kp_write(RAM_B, s_hat[j]);
        for (int i = 0; i < K; i++) {
            sample_ntt(rho, j, i);                         // A_hat[i][j] = SampleNTT(rho || j || i)
            bcm_acc(t_hat[i]);
        }
    }
    dcache_invalidate();                               // t_hat was accumulated by the DMA
    for (int i = 0; i < K; i++) {
        byte_encode(12, t_hat[i], ek + 384 * i);
        byte_encode(12, s_hat[i], dk_pke + 384 * i);
    }
    memcpy(ek + 384 * K, rho, 32);
}

static void pke_encrypt(const uint8_t *ek, const uint8_t *m, const uint8_t *r, uint8_t *c)   // Algorithm 14
{
    const uint8_t *rho = ek + 384 * K;
    for (int i = 0; i < K; i++) byte_decode(12, ek + 384 * i, t_hat[i]);
    for (int i = 0; i < K; i++) { sample_cbd(ETA1, r, i, y_hat[i]); ntt_poly(y_hat[i]); }
    memset(u_acc, 0, sizeof u_acc);
    memset(v_acc, 0, sizeof v_acc);
    for (int j = 0; j < K; j++) {
        kp_write(RAM_B, y_hat[j]);
        for (int i = 0; i < K; i++) {
            sample_ntt(rho, i, j);                         // (A_hat^T)[i][j] = A_hat[j][i] = SampleNTT(rho || i || j)
            bcm_acc(u_acc[i]);
        }
        uint32_t t0 = cycles();
        kp_write(RAM_A, t_hat[j]);                         // t_hat^T o y_hat
        prof_poly += cycles() - t0;
        bcm_acc(v_acc);
    }
    for (int i = 0; i < K; i++) {                          // u = NTT^-1(...) + e1, compressed
        intt_poly(u_acc[i]);
        sample_cbd(ETA2, r, K + i, tmp);
        for (int n = 0; n < N; n++) tmp[n] = compress(DU, addq(u_acc[i][n], tmp[n]));
        byte_encode(DU, tmp, c + 32 * DU * i);
    }
    intt_poly(v_acc);                                      // v = NTT^-1(...) + e2 + mu, compressed
    sample_cbd(ETA2, r, 2 * K, tmp);
    for (int n = 0; n < N; n++) {
        uint32_t mu = (m[n >> 3] >> (n & 7)) & 1 ? (Q + 1) / 2 : 0;    // Decompress_1(ByteDecode_1(m))
        tmp[n] = compress(DV, addq(addq(v_acc[n], tmp[n]), mu));
    }
    byte_encode(DV, tmp, c + 32 * DU * K);
}

static void pke_decrypt(const uint8_t *dk_pke, const uint8_t *c, uint8_t *m)   // Algorithm 15
{
    memset(v_acc, 0, sizeof v_acc);
    for (int i = 0; i < K; i++) {
        byte_decode(DU, c + 32 * DU * i, tmp);
        for (int n = 0; n < N; n++) tmp[n] = decompress(DU, tmp[n]);
        uint32_t t0 = cycles();
        kp_write(RAM_A, tmp);
        kp_run(OP_NTT);                                    // NTT(u'[i]) stays in RAM A
        byte_decode(12, dk_pke + 384 * i, tmp);
        kp_write(RAM_B, tmp);                              // s_hat[i]
        prof_poly += cycles() - t0;
        bcm_acc(v_acc);
    }
    intt_poly(v_acc);
    byte_decode(DV, c + 32 * DU * K, tmp);
    memset(m, 0, 32);
    for (int n = 0; n < N; n++) {
        uint32_t w = subq(decompress(DV, tmp[n]), v_acc[n]);
        m[n >> 3] |= compress(1, w) << (n & 7);
    }
}

// ---------------- ML-KEM (sections 6 and 7) ----------------
void mlkem_keygen(const uint8_t *d, const uint8_t *z, uint8_t *ek, uint8_t *dk)
{
    pke_keygen(d, ek, dk);
    memcpy(dk + 384 * K, ek, MLKEM_EK_LEN);
    hash2(SHA3_256, ek, MLKEM_EK_LEN, 0, 0, dk + 768 * K + 32, 32);
    memcpy(dk + 768 * K + 64, z, 32);
}

void mlkem_encaps(const uint8_t *ek, const uint8_t *m, uint8_t *key, uint8_t *c)
{
    uint8_t h[32], g[64];
    hash2(SHA3_256, ek, MLKEM_EK_LEN, 0, 0, h, 32);
    hash2(SHA3_512, m, 32, h, 32, g, 64);                // (K, r) = G(m || H(ek))
    pke_encrypt(ek, m, g + 32, c);
    memcpy(key, g, 32);
}

static uint8_t c2[MLKEM_CT_LEN];

void mlkem_decaps(const uint8_t *dk, const uint8_t *c, uint8_t *key)
{
    const uint8_t *ek = dk + 384 * K, *h = dk + 768 * K + 32, *z = dk + 768 * K + 64;
    uint8_t m[32], g[64], kbar[32];
    pke_decrypt(dk, c, m);
    hash2(SHA3_512, m, 32, h, 32, g, 64);                // (K', r') = G(m' || h)
    hash2(SHAKE256, z, 32, c, MLKEM_CT_LEN, kbar, 32);   // K_bar = J(z || c)
    pke_encrypt(ek, m, g + 32, c2);
    uint32_t diff = 0;
    for (int i = 0; i < MLKEM_CT_LEN; i++) diff |= c[i] ^ c2[i];
    uint8_t mask = (uint8_t)(0u - ((diff | (0u - diff)) >> 31));   // 0xFF if c != c', without a branch
    for (int i = 0; i < 32; i++) key[i] = (g[i] & ~mask) | (kbar[i] & mask);
}

int mlkem_check_ek(const uint8_t *ek)
{
    for (int i = 0; i < K; i++) {                          // ByteEncode_12(ByteDecode_12(ek)) == ek: every value < q
        const uint8_t *p = ek + 384 * i;
        for (int n = 0; n < N; n += 2, p += 3) {
            uint32_t a = p[0] | (p[1] & 15) << 8, b = p[1] >> 4 | p[2] << 4;
            if (a >= Q || b >= Q) return 0;
        }
    }
    return 1;
}

int mlkem_check_dk(const uint8_t *dk)
{
    uint8_t h[32];
    hash2(SHA3_256, dk + 384 * K, MLKEM_EK_LEN, 0, 0, h, 32);
    uint32_t diff = 0;
    for (int i = 0; i < 32; i++) diff |= h[i] ^ dk[768 * K + 32 + i];
    return diff == 0;
}
