// ML-KEM test firmware for the simulation SoC: NIST ACVP cases from vectors_k<K>.h.
//   KeyGen: d, z -> ek, dk; SHAKE256 of both must equal the NIST values
//   Encaps: ek, m -> shared key (must equal NIST) and ciphertext (SHAKE256 must equal NIST)
//   Decaps: dk, c -> shared key, for valid and for modified ciphertexts (implicit rejection)
//   Key checks: encapsulation key modulus check, decapsulation key hash check
//   Round trip: KeyGen, Encaps, Decaps on our own key; a changed ciphertext must give J(z || c)
// Ends the simulation with exit code = number of wrong results.
#include <stdint.h>
#include "../mldsa_regs.h"
#include "mlkem.h"
#include "../shake_io.h"
#include "../trng_io.h"
#if MLKEM_K == 2
#include "vectors_k2.h"
#elif MLKEM_K == 3
#include "vectors_k3.h"
#else
#include "vectors_k4.h"
#endif

#define CON CON_ADDR

static void putch(char c) { REG(CON) = (uint8_t)c; }
static void puts_(const char *s) { while (*s) putch(*s++); }
static void putdec(uint32_t v)
{
    char buf[11];
    int n = 0;
    do { buf[n++] = '0' + v % 10; v /= 10; } while (v);
    while (n) putch(buf[--n]);
}
static int same32(const uint8_t *a, const uint8_t *b)
{
    int d = 0;
    for (int i = 0; i < 32; i++) d |= a[i] ^ b[i];
    return d == 0;
}
static void prof(uint32_t dt)
{
    puts_(", cycles "); putdec(dt);
    puts_(" (samplers incl. their hashing "); putdec(prof_sample); puts_(", poly unit "); putdec(prof_poly); puts_(")\n");
    prof_sample = prof_poly = 0;
}

static uint8_t ek[MLKEM_EK_LEN], dk[MLKEM_DK_LEN], c[MLKEM_CT_LEN], key[32], key2[32], h[32], h2[32];

int main(void)
{
    int fails = 0;
    puts_(MLKEM_NAME " on " CPU_NAME ", NIST ACVP cases\n");

    for (int n = 0; n < NKG; n++) {
        uint32_t t0 = cycles();
        mlkem_keygen(KG[n].d, KG[n].z, ek, dk);
        uint32_t dt = cycles() - t0;
        mlkem_shake256(ek, MLKEM_EK_LEN, h, 32);
        mlkem_shake256(dk, MLKEM_DK_LEN, h2, 32);
        int pass = same32(h, KG[n].hek) && same32(h2, KG[n].hdk);
        fails += !pass;
        puts_("keyGen tcId "); putdec(KG[n].tc); puts_(pass ? ": ek and dk match NIST" : ": ek or dk WRONG");
        prof(dt);
    }
    for (int n = 0; n < NEN; n++) {
        uint32_t t0 = cycles();
        mlkem_encaps(EN[n].ek, EN[n].m, key, c);
        uint32_t dt = cycles() - t0;
        mlkem_shake256(c, MLKEM_CT_LEN, h, 32);
        int pass = same32(key, EN[n].key) && same32(h, EN[n].hc);
        fails += !pass;
        puts_("encapsulation tcId "); putdec(EN[n].tc); puts_(pass ? ": key and c match NIST" : ": key or c WRONG");
        prof(dt);
    }
    for (int n = 0; n < NDE; n++) {
        uint32_t t0 = cycles();
        mlkem_decaps(DE[n].dk, DE[n].c, key);
        uint32_t dt = cycles() - t0;
        int pass = same32(key, DE[n].key);
        fails += !pass;
        puts_("decapsulation tcId "); putdec(DE[n].tc); puts_(pass ? ": key matches NIST" : ": key WRONG");
        prof(dt);
    }
    for (int n = 0; n < NCK; n++) {
        int ok = CK[n].is_ek ? mlkem_check_ek(CK[n].key) : mlkem_check_dk(CK[n].key);
        int pass = ok == (int)CK[n].expect;
        fails += !pass;
        puts_(CK[n].is_ek ? "encapsulation key check tcId " : "decapsulation key check tcId ");
        putdec(CK[n].tc); puts_(ok ? ": passes" : ": fails"); puts_(pass ? " (expected)\n" : " (WRONG)\n");
    }
    {   // round trip on our own key
        static const uint8_t d[32] = {1, 2, 3}, z[32] = {4, 5, 6}, msg[32] = {7, 8, 9};
        mlkem_keygen(d, z, ek, dk);
        mlkem_encaps(ek, msg, key, c);
        mlkem_decaps(dk, c, key2);
        int ok1 = same32(key, key2);
        c[17] ^= 0x10;
        mlkem_decaps(dk, c, key2);
        static uint8_t jz[32 + MLKEM_CT_LEN];
        for (int i = 0; i < 32; i++) jz[i] = z[i];
        for (int i = 0; i < MLKEM_CT_LEN; i++) jz[32 + i] = c[i];
        mlkem_shake256(jz, sizeof jz, h, 32);
        int ok2 = !same32(key, key2) && same32(key2, h);
        int pass = ok1 && ok2 && mlkem_check_ek(ek) && mlkem_check_dk(dk);
        fails += !pass;
        puts_("round trip: decapsulated key "); puts_(ok1 ? "equals" : "DIFFERS FROM");
        puts_(" the encapsulated one, changed ciphertext gives "); puts_(ok2 ? "J(z || c)" : "A WRONG KEY");
        puts_(pass ? " (expected)\n" : " (WRONG)\n");
    }
    {   // on-chip entropy: the simulation model of the source is $urandom, so this checks the path only
        static uint8_t s1[64], s2[64];
        trng_on();
        uint32_t t0 = cycles();
        int e = trng_bytes(s1, 64);
        uint32_t dt = cycles() - t0;
        e |= trng_bytes(s2, 64);
        trng_off();
        int diff = 0, zero = 1;
        for (int i = 0; i < 64; i++) { diff |= s1[i] ^ s2[i]; zero &= s1[i] == 0; }
        int pass = !e && diff && !zero;
        fails += !pass;
        puts_(pass ? "trng: two 64-byte seeds, health tests passed, they differ" : "trng: WRONG");
        puts_(", cycles per seed "); putdec(dt); puts_("\n");
    }
    puts_(fails ? "RESULT: FAIL\n" : "RESULT: PASS\n");
    return fails;
}
