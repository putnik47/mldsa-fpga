// ML-DSA-44 Verify_internal on the accelerators, see mldsa_verify.c
#pragma once
#include <stdint.h>

#define MLDSA44_PK_LEN  1312
#define MLDSA44_SIG_LEN 2420

// 1 = signature valid. msg is M' (for the external interface: 0x00 || len(ctx) || ctx || M).
int mldsa44_verify(const uint8_t *pk, const uint8_t *msg, uint32_t mlen, const uint8_t *sig);

// cycles spent in ExpandA, in H(pk) and H(tr || M'), and in the A*z products; add up, reset by the caller
extern uint32_t prof_expand, prof_hash, prof_poly;
// 1 if built with the rej_sampler block, 0 for the software rejection sampling
extern const int mldsa_hw_sampler;
