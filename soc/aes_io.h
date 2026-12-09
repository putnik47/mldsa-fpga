// AES-256-GCM (SP 800-38D) and CTR_DRBG with AES-256 (SP 800-90A Rev. 1, no derivation function) on the
// AES and GHASH cores (aes/aes_core.sv, aes/ghash.sv). Include after mldsa_regs.h.
//
// GCM: every counter block is encrypted by aes_core, every AAD and ciphertext block goes through ghash; the
// CPU moves the data and XORs the key stream. The GHASH of one block runs while the next counter block is
// encrypted.
// CTR_DRBG without a derivation function needs full-entropy input (SP 800-90A 10.2.1): soc/trng_io.h gives
// it (SHA3-256 conditioning, SP 800-90B 3.1.5.1.2), 48 bytes per instantiate and reseed.
#ifndef AES_IO_H
#define AES_IO_H
#include <stdint.h>

#define AES_KEY  (MLDSA_BASE + 0x200100u)
#define AES_IN   (MLDSA_BASE + 0x200120u)
#define AES_OUT  (MLDSA_BASE + 0x200130u)
#define AES_Y    (MLDSA_BASE + 0x200140u)
#define AES_CTRL (MLDSA_BASE + 0x200150u)
enum { AES_GO = 1, GH_STEP = 2, GH_CLEAR = 4, GH_SETH = 8 };

static inline uint32_t aes_ld(const uint8_t *p)          // little-endian, any alignment
{
    return p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}
static inline void aes_st(uint8_t *p, uint32_t w)
{
    p[0] = w; p[1] = w >> 8; p[2] = w >> 16; p[3] = w >> 24;
}
static inline void aes_wait(uint32_t mask) { while (REG(AES_CTRL) & mask) ; }

static void aes_set_key(const uint8_t key[32])
{
    for (int i = 0; i < 8; i++) REG(AES_KEY + 4 * i) = aes_ld(key + 4 * i);
}
#define ALIGNED(p) (((uintptr_t)(p) & 3) == 0)
static void aes_in(const uint8_t b[16])
{
    if (ALIGNED(b)) { const uint32_t *w = (const uint32_t *)b; for (int i = 0; i < 4; i++) REG(AES_IN + 4 * i) = w[i]; }
    else for (int i = 0; i < 4; i++) REG(AES_IN + 4 * i) = aes_ld(b + 4 * i);
}
static void aes_out(uint8_t b[16])
{
    if (ALIGNED(b)) { uint32_t *w = (uint32_t *)b; for (int i = 0; i < 4; i++) w[i] = REG(AES_OUT + 4 * i); }
    else for (int i = 0; i < 4; i++) aes_st(b + 4 * i, REG(AES_OUT + 4 * i));
}
// out = AES-256(key set by aes_set_key, in)
static void aes_encrypt(const uint8_t in[16], uint8_t out[16])
{
    aes_wait(1);                                          // GHASH may still run: it took IN when started
    aes_in(in);
    REG(AES_CTRL) = AES_GO;
    aes_wait(1);
    aes_out(out);
}

// ---------------- GCM ----------------
static void gh_block(const uint8_t *b, uint32_t n)        // one block, zero-padded if n < 16
{
    uint32_t t[4];
    if (n < 16) {
        uint8_t *tb = (uint8_t *)t;
        for (uint32_t i = 0; i < 16; i++) tb[i] = i < n ? b[i] : 0;
        b = tb;
    }
    aes_wait(2);                                          // the AES core took IN when it was started
    aes_in(b);
    REG(AES_CTRL) = GH_STEP;
}
static void gh_data(const uint8_t *p, uint32_t n)
{
    for (uint32_t i = 0; i < n; i += 16) gh_block(p + i, n - i < 16 ? n - i : 16);
}
static void gh_lengths(uint32_t a, uint32_t c)            // [len(A)]64 || [len(C)]64 in bits
{
    uint8_t t[16] = {0};
    for (int i = 0; i < 4; i++) { t[7 - i] = (8 * a) >> (8 * i); t[15 - i] = (8 * c) >> (8 * i); }
    t[3] = a >> 29; t[11] = c >> 29;
    gh_block(t, 16);
}
static void inc32(uint8_t cb[16])
{
    for (int i = 15; i >= 12; i--) if (++cb[i]) break;
}

// J0 from the IV (SP 800-38D 7.1 step 2); needs H loaded
static void gcm_j0(const uint8_t *iv, uint32_t ivlen, uint8_t j0[16])
{
    if (ivlen == 12) {
        for (int i = 0; i < 12; i++) j0[i] = iv[i];
        j0[12] = j0[13] = j0[14] = 0; j0[15] = 1;
        return;
    }
    REG(AES_CTRL) = GH_CLEAR;
    gh_data(iv, ivlen);
    gh_lengths(0, ivlen);
    aes_wait(2);
    for (int i = 0; i < 4; i++) aes_st(j0 + 4 * i, REG(AES_Y + 4 * i));
}

// AES-256-GCM. enc = 1: out = ciphertext, tag (tlen bytes) written. enc = 0: out = plaintext, returns 0 if
// the tag matches, -1 otherwise (the plaintext must then be discarded; out is cleared).
__attribute__((unused)) static int aes_gcm(int enc, const uint8_t key[32], const uint8_t *iv, uint32_t ivlen,
                   const uint8_t *aad, uint32_t alen, const uint8_t *in, uint32_t n,
                   uint8_t *out, uint8_t *tag, uint32_t tlen)
{
    uint8_t j0[16] __attribute__((aligned(4))), cb[16] __attribute__((aligned(4)));
    uint8_t ks[16] __attribute__((aligned(4))), s[16];
    aes_set_key(key);
    for (int i = 0; i < 16; i++) cb[i] = 0;
    aes_encrypt(cb, ks);                                  // H = E(K, 0^128)
    REG(AES_CTRL) = GH_SETH | GH_CLEAR;
    gcm_j0(iv, ivlen, j0);
    REG(AES_CTRL) = GH_CLEAR;
    gh_data(aad, alen);
    for (int i = 0; i < 16; i++) cb[i] = j0[i];
    for (uint32_t off = 0; off < n; off += 16) {
        uint32_t m = n - off < 16 ? n - off : 16;
        inc32(cb);
        if (m == 16 && ALIGNED(in + off) && ALIGNED(out + off)) {    // fast path: whole words
            const uint32_t *iw = (const uint32_t *)(in + off);
            uint32_t *ow = (uint32_t *)(out + off);
            aes_wait(1);
            aes_in(cb);
            REG(AES_CTRL) = AES_GO;
            if (!enc) gh_block(in + off, 16);            // before out is written: in and out may be the same
            aes_wait(1);
            for (int i = 0; i < 4; i++) ow[i] = iw[i] ^ REG(AES_OUT + 4 * i);
            if (enc) gh_block(out + off, 16);
            continue;
        }
        aes_encrypt(cb, ks);
        uint8_t c[16];
        for (uint32_t i = 0; i < m; i++) {
            uint8_t x = in[off + i];
            out[off + i] = x ^ ks[i];
            c[i] = enc ? out[off + i] : x;
        }
        gh_block(c, m);
    }
    gh_lengths(alen, n);
    aes_encrypt(j0, ks);                                  // E(K, J0)
    aes_wait(2);
    for (int i = 0; i < 4; i++) aes_st(s + 4 * i, REG(AES_Y + 4 * i));
    if (enc) {
        for (uint32_t i = 0; i < tlen; i++) tag[i] = s[i] ^ ks[i];
        return 0;
    }
    uint8_t d = 0;
    for (uint32_t i = 0; i < tlen; i++) d |= tag[i] ^ s[i] ^ ks[i];
    if (d) { for (uint32_t i = 0; i < n; i++) out[i] = 0; return -1; }
    return 0;
}

// ---------------- CTR_DRBG, AES-256, no derivation function ----------------
typedef struct { uint8_t key[32], v[16]; uint32_t reseed_counter; } ctr_drbg;

static void drbg_inc(uint8_t v[16])
{
    for (int i = 15; i >= 0; i--) if (++v[i]) break;
}
// CTR_DRBG_Update (SP 800-90A 10.2.1.2); provided: 48 bytes or NULL for zeros
static void drbg_update(ctr_drbg *d, const uint8_t *provided)
{
    uint8_t t[48];
    aes_set_key(d->key);
    for (int b = 0; b < 3; b++) {
        drbg_inc(d->v);
        aes_encrypt(d->v, t + 16 * b);
    }
    if (provided) for (int i = 0; i < 48; i++) t[i] ^= provided[i];
    for (int i = 0; i < 32; i++) d->key[i] = t[i];
    for (int i = 0; i < 16; i++) d->v[i] = t[32 + i];
}
// seed material = entropy (48 bytes, full entropy) xor the input padded with zeros (at most 48 bytes)
static void drbg_seed(ctr_drbg *d, const uint8_t entropy[48], const uint8_t *in, uint32_t inlen)
{
    uint8_t s[48];
    for (uint32_t i = 0; i < 48; i++) s[i] = entropy[i] ^ (i < inlen ? in[i] : 0);
    drbg_update(d, s);
    d->reseed_counter = 1;
}
static void drbg_instantiate(ctr_drbg *d, const uint8_t entropy[48], const uint8_t *perso, uint32_t plen)
{
    for (int i = 0; i < 32; i++) d->key[i] = 0;
    for (int i = 0; i < 16; i++) d->v[i] = 0;
    drbg_seed(d, entropy, perso, plen);
}
static void drbg_reseed(ctr_drbg *d, const uint8_t entropy[48], const uint8_t *add, uint32_t alen)
{
    drbg_seed(d, entropy, add, alen);
}
// n bytes (at most 65536 per request, SP 800-90A table 3); additional input at most 48 bytes
static void drbg_generate(ctr_drbg *d, uint8_t *out, uint32_t n, const uint8_t *add, uint32_t alen)
{
    uint8_t a[48];
    for (uint32_t i = 0; i < 48; i++) a[i] = i < alen ? add[i] : 0;
    if (alen) drbg_update(d, a);
    aes_set_key(d->key);
    for (uint32_t off = 0; off < n; off += 16) {
        uint8_t b[16];
        drbg_inc(d->v);
        if (n - off >= 16 && ALIGNED(out + off)) { aes_encrypt(d->v, out + off); continue; }
        aes_encrypt(d->v, b);
        for (uint32_t i = 0; i < 16 && off + i < n; i++) out[off + i] = b[i];
    }
    drbg_update(d, a);
    d->reseed_counter++;
}
#endif
