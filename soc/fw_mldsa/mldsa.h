// ML-DSA-44, 65 or 87 (FIPS 204) on the accelerators, see mldsa.c. The parameter set is a build option:
// -DMLDSA_LEVEL=44 (default), 65 or 87; the hardware is the same for all three.
#pragma once
#include <stdint.h>

#ifndef MLDSA_LEVEL
#define MLDSA_LEVEL 44
#endif

// FIPS 204 Table 1
#if MLDSA_LEVEL == 44
#define MLDSA_K       4
#define MLDSA_L       4
#define MLDSA_ETA     2
#define MLDSA_TAU     39
#define MLDSA_G1_BITS 17            // gamma1 = 2^17
#define MLDSA_GAMMA2  95232         // (q - 1) / 88
#define MLDSA_OMEGA   80
#define MLDSA_CT_LEN  32            // lambda / 4
#elif MLDSA_LEVEL == 65
#define MLDSA_K       6
#define MLDSA_L       5
#define MLDSA_ETA     4
#define MLDSA_TAU     49
#define MLDSA_G1_BITS 19
#define MLDSA_GAMMA2  261888        // (q - 1) / 32
#define MLDSA_OMEGA   55
#define MLDSA_CT_LEN  48
#elif MLDSA_LEVEL == 87
#define MLDSA_K       8
#define MLDSA_L       7
#define MLDSA_ETA     2
#define MLDSA_TAU     60
#define MLDSA_G1_BITS 19
#define MLDSA_GAMMA2  261888
#define MLDSA_OMEGA   75
#define MLDSA_CT_LEN  64
#else
#error "MLDSA_LEVEL must be 44, 65 or 87"
#endif

// encoded sizes (FIPS 204 Table 2): 1312 / 2560 / 2420, 1952 / 4032 / 3309, 2592 / 4896 / 4627 bytes
#define MLDSA_S_BYTES  (MLDSA_ETA == 2 ? 96 : 128)           // s1, s2: 3 or 4 bits per coefficient
#define MLDSA_Z_BYTES  (32 * (MLDSA_G1_BITS + 1))            // z: 18 or 20 bits per coefficient
#define MLDSA_PK_LEN   (32 + 320 * MLDSA_K)
#define MLDSA_SK_LEN   (128 + (MLDSA_K + MLDSA_L) * MLDSA_S_BYTES + 416 * MLDSA_K)
#define MLDSA_SIG_LEN  (MLDSA_CT_LEN + MLDSA_L * MLDSA_Z_BYTES + MLDSA_OMEGA + MLDSA_K)

#define MLDSA_STR_(x) #x
#define MLDSA_STR(x)  MLDSA_STR_(x)
#define MLDSA_NAME    "ML-DSA-" MLDSA_STR(MLDSA_LEVEL)

// KeyGen_internal: 32-byte seed xi -> public key, secret key
void mldsa_keygen(const uint8_t *xi, uint8_t *pk, uint8_t *sk);

// Sign_internal on M' = pre || msg (pure ML-DSA: pre = 0x00, len(ctx), ctx). rnd = 32 bytes, all zero for
// the deterministic variant. Returns the number of attempts of the rejection loop (0 = gave up).
uint32_t mldsa_sign(const uint8_t *sk, const uint8_t *pre, uint32_t prelen, const uint8_t *msg, uint32_t mlen,
                    const uint8_t *rnd, uint8_t *sig);

// Verify_internal: 1 = signature valid. msg is M' (for the external interface: 0x00 || len(ctx) || ctx || M).
int mldsa_verify(const uint8_t *pk, const uint8_t *msg, uint32_t mlen, const uint8_t *sig);
// the same on M' = pre || msg, so a message in place needs no copy (the secure boot ROM, board/fw/boot.c)
int mldsa_verify_pre(const uint8_t *pk, const uint8_t *pre, uint32_t prelen, const uint8_t *msg, uint32_t mlen,
                     const uint8_t *sig);

// cycles in ExpandA and in H(pk) / H(tr || M'), cycles of the A*z products in Verify, Sign attempts;
// reset by the caller
extern uint32_t prof_expand, prof_hash, prof_poly, prof_attempts;
// Sign profile, cycles per phase summed over all attempts of the last mldsa_sign call
enum { SP_SETUP,   // unpack sk, NTT(s1), NTT(s2), NTT(t0), mu, rho''
       SP_MASK,    // ExpandMask: SHAKE256 and the unpacking (CPU)
       SP_NTT_Y,   // NTT(y)
       SP_AY,      // w = A * NTT(y): ExpandA, products, accumulation, INTT
       SP_W1,      // HighBits(w) and w1Encode (CPU)
       SP_HC,      // c~ = H(mu || w1)
       SP_C,       // SampleInBall and NTT(c)
       SP_CPOLY,   // c*s1, c*s2, c*t0: products and INTT
       SP_Z,       // z = y + c*s1, norm check, packing (CPU)
       SP_R0,      // w - c*s2, Decompose, norm check (CPU)
       SP_HINT,    // MakeHint, norm check of c*t0, hint packing (CPU)
       SP_N };
extern uint32_t prof_sign[SP_N];
// 1 if built with the rej_sampler block, 0 for the software rejection sampling
extern const int mldsa_hw_sampler;

// SHAKE256 on the accelerator
void mldsa_shake256(const uint8_t *data, uint32_t n, uint8_t *out, uint32_t outlen);
