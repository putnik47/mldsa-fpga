// ML-DSA-44 on the accelerators, see mldsa44.c
#pragma once
#include <stdint.h>

#define MLDSA44_PK_LEN  1312
#define MLDSA44_SK_LEN  2560
#define MLDSA44_SIG_LEN 2420

// KeyGen_internal: 32-byte seed xi -> public key, secret key
void mldsa44_keygen(const uint8_t *xi, uint8_t *pk, uint8_t *sk);

// Sign_internal on M' = pre || msg (pure ML-DSA: pre = 0x00, len(ctx), ctx). rnd = 32 bytes, all zero for
// the deterministic variant. Returns the number of attempts of the rejection loop (0 = gave up).
uint32_t mldsa44_sign(const uint8_t *sk, const uint8_t *pre, uint32_t prelen, const uint8_t *msg, uint32_t mlen,
                      const uint8_t *rnd, uint8_t *sig);

// Verify_internal: 1 = signature valid. msg is M' (for the external interface: 0x00 || len(ctx) || ctx || M).
int mldsa44_verify(const uint8_t *pk, const uint8_t *msg, uint32_t mlen, const uint8_t *sig);

// cycles in ExpandA and in H(pk) / H(tr || M'), cycles of the A*z products in Verify, Sign attempts;
// reset by the caller
extern uint32_t prof_expand, prof_hash, prof_poly, prof_attempts;
// 1 if built with the rej_sampler block, 0 for the software rejection sampling
extern const int mldsa_hw_sampler;

// SHAKE256 on the accelerator
void mldsa_shake256(const uint8_t *data, uint32_t n, uint8_t *out, uint32_t outlen);
