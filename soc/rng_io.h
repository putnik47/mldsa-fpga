// The board's random bit generator: CTR_DRBG with AES-256 (soc/aes_io.h, SP 800-90A, no derivation
// function), instantiated and reseeded with 48 bytes of full entropy from the on-chip entropy source
// (soc/trng_io.h: ring oscillators, SP 800-90B health tests, SHA3-256 conditioning). Every secret the board
// makes (key seeds, hedged-signature randomness, GCM IVs) comes from rng_bytes.
// Include after mldsa_regs.h, shake_io.h, trng_io.h and aes_io.h; define RNG_PERSO (a string) first.
#ifndef RNG_IO_H
#define RNG_IO_H
#include <stdint.h>

#define RNG_RESEED_INTERVAL 1024u        // generate requests between reseeds (SP 800-90A allows 2^48)

static ctr_drbg rng_state;
static int rng_ready;

// n bytes (at most 65536); 0 on success, -1 if the entropy source failed a health test while (re)seeding
static int rng_bytes(uint8_t *out, uint32_t n)
{
    if (!rng_ready || rng_state.reseed_counter > RNG_RESEED_INTERVAL) {
        uint8_t e[48];
        trng_on();
        int r = trng_bytes(e, 48);
        trng_off();
        if (r) return -1;
        static const uint8_t perso[] = RNG_PERSO;
        if (!rng_ready) drbg_instantiate(&rng_state, e, perso, sizeof perso - 1);
        else drbg_reseed(&rng_state, e, 0, 0);
        for (int i = 0; i < 48; i++) e[i] = 0;
        rng_ready = 1;
    }
    drbg_generate(&rng_state, out, n, 0, 0);
    return 0;
}
#endif
