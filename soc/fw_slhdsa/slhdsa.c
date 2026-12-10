// SLH-DSA (FIPS 205) Verify, SHAKE parameter sets (slhdsa.h), on the SHAKE accelerator: every F, H, T_l and
// H_msg is one SHAKE256 run. The CPU only moves bytes and keeps the addresses (ADRS). Written from the
// standard, checked against verify/slhdsa.py and NIST ACVP sigVer cases (test firmware main.c).
// Used by the secure boot ROM (board/fw/boot.c) next to ML-DSA-87.
#include <stdint.h>
#include "../mldsa_regs.h"
#include "../shake_io.h"
#include "slhdsa.h"

#define N     SLH_N
#define A     SLH_A
#define K     SLH_K
#define D     SLH_D
#define HP    SLH_HP
#define LEN   SLH_LEN
#define LEN1  (2 * N)
#define TREE_BITS (SLH_H - HP)                     // bits of idx_tree (54 to 64)
enum { WOTS_HASH = 0, WOTS_PK = 1, TREE = 2, FORS_TREE = 3, FORS_ROOTS = 4 };
enum { SHAKE256 = 1 };
enum { KP = 20, CH = 24, HS = 28 };                // ADRS words: key pair, chain / tree height, hash / tree index

uint32_t slh_hashes;

// one SHAKE256 input of F and H in one piece, so that the DMA takes it: PK.seed || ADRS || message
static uint32_t buf32[(N + 32 + 2 * N) / 4];
#define BUF  ((uint8_t *)buf32)
#define BADR (BUF + N)
#define BMSG (BUF + N + 32)
// WOTS+ chain ends, or the FORS roots (K <= LEN in every set)
static uint32_t tmp32[LEN * N / 4];
#define TMP ((uint8_t *)tmp32)

// weak: the boot ROM also links mldsa.c, which has its own
__attribute__((weak)) void *memcpy(void *d, const void *s, unsigned n)
{
    uint8_t *p = d; const uint8_t *q = s; while (n--) *p++ = *q++; return d;
}
__attribute__((weak)) void *memset(void *d, int c, unsigned n) { uint8_t *p = d; while (n--) *p++ = c; return d; }

static void cp(uint8_t *d, const uint8_t *s, uint32_t n) { while (n--) *d++ = *s++; }
static void put32(uint8_t *a, uint32_t v) { a[0] = v >> 24; a[1] = v >> 16; a[2] = v >> 8; a[3] = v; }
static uint32_t get32(const uint8_t *a) { return (uint32_t)a[0] << 24 | a[1] << 16 | a[2] << 8 | a[3]; }
static void set_tree(uint8_t *a, uint32_t hi, uint32_t lo) { put32(a + 4, 0); put32(a + 8, hi); put32(a + 12, lo); }
static void set_type(uint8_t *a, uint32_t t)        // setTypeAndClear
{
    put32(a + 16, t);
    for (int i = 20; i < 32; i++) a[i] = 0;
}

// F, H, T_l: SHAKE256(PK.seed || ADRS || in, 8n); in and out may be the same buffer
static void thash(const uint8_t *adrs, const uint8_t *in, uint32_t inlen, uint8_t *out)
{
    cp(BADR, adrs, 32);
    sh_start(SHAKE256);
    if (inlen <= 2 * N) {
        cp(BMSG, in, inlen);
        sh_absorb(BUF, N + 32 + inlen);
    } else {
        sh_absorb(BUF, N + 32);
        sh_absorb(in, inlen);
    }
    sh_finish();
    sh_read(out, N);
    slh_hashes++;
}

// bits [i*b, (i+1)*b) of x, most significant first: base_2b (Algorithm 4), element i
static uint32_t base2b(const uint8_t *x, uint32_t b, uint32_t i)
{
    uint32_t v = 0;
    for (uint32_t t = i * b; t < (i + 1) * b; t++) v = v << 1 | ((x[t >> 3] >> (7 - (t & 7))) & 1);
    return v;
}

// WOTS+ message and checksum digits (lg_w = 4, len2 = 3)
static void wots_digits(const uint8_t *msg, uint8_t *d)
{
    uint32_t csum = 0;
    for (int i = 0; i < LEN1; i++) {
        d[i] = (i & 1) ? msg[i >> 1] & 15 : msg[i >> 1] >> 4;
        csum += 15 - d[i];
    }
    csum <<= 4;                                    // (8 - len2 * lg_w % 8) % 8 = 4 bits
    d[LEN1] = (csum >> 12) & 15;
    d[LEN1 + 1] = (csum >> 8) & 15;
    d[LEN1 + 2] = (csum >> 4) & 15;
}

// wots_pkFromSig (Algorithm 8): each chain from its signature value up to w - 1, then T_len of the ends
static void wots_pk_from_sig(const uint8_t *sig, const uint8_t *msg, uint8_t *adrs, uint8_t *pk)
{
    uint8_t d[LEN], pa[32];
    wots_digits(msg, d);
    for (int i = 0; i < LEN; i++) {
        uint8_t *x = TMP + i * N;
        put32(adrs + CH, i);
        cp(x, sig + i * N, N);
        for (uint32_t j = d[i]; j < 15; j++) {       // chain (Algorithm 5)
            put32(adrs + HS, j);
            thash(adrs, x, N, x);
        }
    }
    cp(pa, adrs, 32);
    set_type(pa, WOTS_PK);
    put32(pa + KP, get32(adrs + KP));
    thash(pa, TMP, LEN * N, pk);
}

// climb a Merkle tree from a leaf with its authentication path; the tree index is already in adrs
static void auth_path(uint8_t *node, uint32_t idx, const uint8_t *auth, int height, uint8_t *adrs)
{
    uint8_t pair[2 * N];
    for (int j = 0; j < height; j++) {
        uint32_t ti = get32(adrs + HS);
        put32(adrs + CH, j + 1);
        if (((idx >> j) & 1) == 0) {
            put32(adrs + HS, ti >> 1);
            cp(pair, node, N); cp(pair + N, auth + j * N, N);
        } else {
            put32(adrs + HS, (ti - 1) >> 1);
            cp(pair, auth + j * N, N); cp(pair + N, node, N);
        }
        thash(adrs, pair, 2 * N, node);
    }
}

// xmss_pkFromSig (Algorithm 11); msg and root may be the same buffer
static void xmss_pk_from_sig(uint32_t idx, const uint8_t *sig, const uint8_t *msg, uint8_t *adrs, uint8_t *root)
{
    set_type(adrs, WOTS_HASH);
    put32(adrs + KP, idx);
    wots_pk_from_sig(sig, msg, adrs, root);
    set_type(adrs, TREE);
    put32(adrs + HS, idx);
    auth_path(root, idx, sig + LEN * N, HP, adrs);
}

// fors_pkFromSig (Algorithm 17)
static void fors_pk_from_sig(const uint8_t *sig, const uint8_t *md, uint8_t *adrs, uint8_t *pk)
{
    uint8_t pa[32];
    for (int i = 0; i < K; i++) {
        const uint8_t *part = sig + i * (A + 1) * N;
        uint32_t x = base2b(md, A, i);
        uint8_t *node = TMP + i * N;
        put32(adrs + CH, 0);
        put32(adrs + HS, ((uint32_t)i << A) + x);
        thash(adrs, part, N, node);
        auth_path(node, x, part + N, A, adrs);
    }
    cp(pa, adrs, 32);
    set_type(pa, FORS_ROOTS);
    put32(pa + KP, get32(adrs + KP));
    thash(pa, TMP, K * N, pk);
}

int slh_verify_pre(const uint8_t *pk, const uint8_t *pre, uint32_t prelen, const uint8_t *msg, uint32_t mlen,
                   const uint8_t *sig)
{
    const uint8_t *pk_root = pk + N;
    uint8_t digest[SLH_M], adrs[32], node[N];
    slh_hashes = 0;
    cp(BUF, pk, N);                                  // PK.seed stays at the front of every F / H input

    // digest = H_msg(R, PK.seed, PK.root, M') = SHAKE256(R || PK.seed || PK.root || M', 8m)
    sh_start(SHAKE256);
    sh_absorb(sig, N);
    sh_absorb(pk, 2 * N);
    if (prelen) sh_absorb(pre, prelen);
    sh_absorb(msg, mlen);
    sh_finish();
    sh_read(digest, SLH_M);
    slh_hashes++;

    // md, idx_tree (TREE_BITS, as hi:lo), idx_leaf (HP bits)
    const int ka = (K * A + 7) / 8, tb = (TREE_BITS + 7) / 8, lb = (HP + 7) / 8;
    uint32_t hi = 0, lo = 0, leaf = 0;
    for (int i = 0; i < tb; i++) {
        hi = hi << 8 | lo >> 24;
        lo = lo << 8 | digest[ka + i];
    }
#if TREE_BITS < 64
    hi &= (1u << (TREE_BITS - 32)) - 1;
#endif
    for (int i = 0; i < lb; i++) leaf = leaf << 8 | digest[ka + tb + i];
    leaf &= (1u << HP) - 1;

    for (int i = 0; i < 32; i++) adrs[i] = 0;
    set_tree(adrs, hi, lo);
    set_type(adrs, FORS_TREE);
    put32(adrs + KP, leaf);
    fors_pk_from_sig(sig + N, digest, adrs, node);

    // ht_verify (Algorithm 13): d XMSS trees, each signs the root of the one below
    const uint8_t *s = sig + N + K * (1 + A) * N;
    for (int i = 0; i < 32; i++) adrs[i] = 0;
    set_tree(adrs, hi, lo);
    xmss_pk_from_sig(leaf, s, node, adrs, node);
    for (int j = 1; j < D; j++) {
        leaf = lo & ((1u << HP) - 1);
        lo = lo >> HP | hi << (32 - HP);
        hi >>= HP;
        s += (HP + LEN) * N;
        put32(adrs, j);                              // layer address
        set_tree(adrs, hi, lo);
        xmss_pk_from_sig(leaf, s, node, adrs, node);
    }
    int diff = 0;
    for (int i = 0; i < N; i++) diff |= node[i] ^ pk_root[i];
    return diff == 0;
}
