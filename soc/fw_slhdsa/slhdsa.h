// SLH-DSA (FIPS 205) Verify for the SHAKE parameter sets on the SHAKE accelerator. Parameter set at build
// time: -DSLH_SET=256s (default; 128s, 128f, 192s, 192f, 256f also work). Verify only: the board signs
// nothing with SLH-DSA, the images of the secure boot ROM are signed with OpenSSL 3.5.
#pragma once
#include <stdint.h>

#define SLH_STR_(x) #x
#define SLH_STR(x)  SLH_STR_(x)
#ifndef SLH_SET
#define SLH_SET 256s
#endif
#define SLH_ID_128s 1
#define SLH_ID_128f 2
#define SLH_ID_192s 3
#define SLH_ID_192f 4
#define SLH_ID_256s 5
#define SLH_ID_256f 6
#define SLH_ID_(s)  SLH_ID_##s
#define SLH_ID(s)   SLH_ID_(s)

//                                   n   h   d  h'  a   k
#if SLH_ID(SLH_SET) == SLH_ID_128s
#define SLH_N 16
#define SLH_H 63
#define SLH_D 7
#define SLH_A 12
#define SLH_K 14
#define SLH_M 30
#elif SLH_ID(SLH_SET) == SLH_ID_128f
#define SLH_N 16
#define SLH_H 66
#define SLH_D 22
#define SLH_A 6
#define SLH_K 33
#define SLH_M 34
#elif SLH_ID(SLH_SET) == SLH_ID_192s
#define SLH_N 24
#define SLH_H 63
#define SLH_D 7
#define SLH_A 14
#define SLH_K 17
#define SLH_M 39
#elif SLH_ID(SLH_SET) == SLH_ID_192f
#define SLH_N 24
#define SLH_H 66
#define SLH_D 22
#define SLH_A 8
#define SLH_K 33
#define SLH_M 42
#elif SLH_ID(SLH_SET) == SLH_ID_256s
#define SLH_N 32
#define SLH_H 64
#define SLH_D 8
#define SLH_A 14
#define SLH_K 22
#define SLH_M 47
#elif SLH_ID(SLH_SET) == SLH_ID_256f
#define SLH_N 32
#define SLH_H 68
#define SLH_D 17
#define SLH_A 9
#define SLH_K 35
#define SLH_M 49
#else
#error "SLH_SET: 128s, 128f, 192s, 192f, 256s or 256f"
#endif
#define SLH_HP      (SLH_H / SLH_D)                          // height of one XMSS tree
#define SLH_LEN     (2 * SLH_N + 3)                          // WOTS+ chains (lg_w = 4: len1 = 2n, len2 = 3)
#define SLH_PK_LEN  (2 * SLH_N)
#define SLH_SIG_LEN ((1 + SLH_K * (1 + SLH_A) + SLH_H + SLH_D * SLH_LEN) * SLH_N)
#define SLH_NAME    "SLH-DSA-SHAKE-" SLH_STR(SLH_SET)

// Verify (Algorithm 20) on M' = pre || msg; pure SLH-DSA: pre = 0x00 || len(ctx) || ctx. 1 = valid.
int slh_verify_pre(const uint8_t *pk, const uint8_t *pre, uint32_t prelen, const uint8_t *msg, uint32_t mlen,
                   const uint8_t *sig);
extern uint32_t slh_hashes;        // SHAKE256 calls of the last slh_verify_pre
