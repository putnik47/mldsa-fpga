// ML-KEM (FIPS 203) on the accelerators, see mlkem.c. The parameter set is chosen at build time:
// MLKEM_K = 2 (ML-KEM-512), 3 (ML-KEM-768, default) or 4 (ML-KEM-1024).
#pragma once
#include <stdint.h>

#ifndef MLKEM_K
#define MLKEM_K 3
#endif
#if MLKEM_K == 2
#define MLKEM_ETA1 3
#define MLKEM_DU   10
#define MLKEM_DV   4
#define MLKEM_NAME "ML-KEM-512"
#elif MLKEM_K == 3
#define MLKEM_ETA1 2
#define MLKEM_DU   10
#define MLKEM_DV   4
#define MLKEM_NAME "ML-KEM-768"
#elif MLKEM_K == 4
#define MLKEM_ETA1 2
#define MLKEM_DU   11
#define MLKEM_DV   5
#define MLKEM_NAME "ML-KEM-1024"
#else
#error "MLKEM_K must be 2, 3 or 4"
#endif
#define MLKEM_ETA2   2
#define MLKEM_EK_LEN (384 * MLKEM_K + 32)
#define MLKEM_DK_LEN (768 * MLKEM_K + 96)
#define MLKEM_CT_LEN (32 * (MLKEM_DU * MLKEM_K + MLKEM_DV))

// KeyGen_internal (Algorithm 16): seeds d, z -> encapsulation key ek, decapsulation key dk
void mlkem_keygen(const uint8_t *d, const uint8_t *z, uint8_t *ek, uint8_t *dk);
// Encaps_internal (Algorithm 17): ek and the 32-byte message m -> shared key (32 bytes), ciphertext c
void mlkem_encaps(const uint8_t *ek, const uint8_t *m, uint8_t *key, uint8_t *c);
// Decaps_internal (Algorithm 18): shared key, or the implicit-rejection key J(z || c) if c is not
// the re-encryption of the decrypted message; the choice is made without a branch
void mlkem_decaps(const uint8_t *dk, const uint8_t *c, uint8_t *key);
// input checks (sections 7.2, 7.3): 1 = passes
int mlkem_check_ek(const uint8_t *ek);
int mlkem_check_dk(const uint8_t *dk);

// SHAKE256 on the accelerator (for test digests)
void mlkem_shake256(const uint8_t *data, uint32_t n, uint8_t *out, uint32_t outlen);

// cycles spent in SampleNTT (hash + sampler) and in the polynomial unit (including data transfer);
// reset by the caller
extern uint32_t prof_sample, prof_poly;
