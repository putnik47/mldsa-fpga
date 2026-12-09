// AES test firmware for the simulation SoC (soc/aes_io.h on aes/aes_core.sv and aes/ghash.sv):
//   AES-256-GCM: NIST CAVP encryption cases (ciphertext and tag must match) and decryption cases (plaintext
//                must match, forged tags must be rejected), IVs of 1, 12 and 128 bytes, truncated tags
//   CTR_DRBG:    NIST ACVP AES-256 cases without the derivation function, with prediction resistance and
//                with reseed; the 512 bytes of the last generate must match
// Ends the simulation with exit code = number of wrong results.
#include <stdint.h>
#include "../mldsa_regs.h"
#include "../aes_io.h"
#include "vectors.h"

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
static int same(const uint8_t *a, const uint8_t *b, uint32_t n)
{
    uint8_t d = 0;
    for (uint32_t i = 0; i < n; i++) d |= a[i] ^ b[i];
    return d == 0;
}

static uint8_t buf[1024], tag[16], big[1024];

int main(void)
{
    int fails = 0;
    puts_("AES-256-GCM and CTR_DRBG on " CPU_NAME ", NIST CAVP / ACVP cases\n");

    int nenc = 0, ndec = 0, nforged = 0, bad = 0;
    for (int i = 0; i < NGCM; i++) {
        const gcm_case *c = &GCM[i];
        if (!c->dec) {
            aes_gcm(1, c->key, c->iv, c->ivlen, c->aad, c->alen, c->in, c->n, buf, tag, c->tlen);
            int ok = same(buf, c->out, c->n) && same(tag, c->tag, c->tlen);
            bad += !ok; nenc++;
        } else {
            for (uint32_t k = 0; k < c->tlen; k++) tag[k] = c->tag[k];
            int r = aes_gcm(0, c->key, c->iv, c->ivlen, c->aad, c->alen, c->in, c->n, buf, tag, c->tlen);
            int ok = c->fail ? r != 0 : (r == 0 && same(buf, c->out, c->n));
            bad += !ok; ndec++; nforged += c->fail;
        }
    }
    fails += bad;
    puts_("GCM: "); putdec(nenc); puts_(" encryptions, "); putdec(ndec); puts_(" decryptions ("); putdec(nforged);
    puts_(" forged tags rejected), "); putdec(bad); puts_(bad ? " WRONG\n" : " wrong\n");

    static uint8_t out[512];
    static ctr_drbg d;
    bad = 0;
    for (int i = 0; i < NDRBG; i++) {
        const drbg_case *c = &DRBG[i];
        drbg_instantiate(&d, c->ent0, c->perso, 48);
        for (uint32_t k = 0; k < c->nsteps; k++) {
            const drbg_step *s = &c->step[k];
            if (s->use == 0) drbg_reseed(&d, s->ent, s->add, 48);
            else if (s->use == 1) drbg_generate(&d, out, 512, s->add, 48);
            else { drbg_reseed(&d, s->ent, s->add, 48); drbg_generate(&d, out, 512, 0, 0); }
        }
        if (!same(out, c->ret, 512)) { bad++; puts_("CTR_DRBG tcId "); putdec(c->tc); puts_(" WRONG\n"); }
    }
    fails += bad;
    puts_("CTR_DRBG: "); putdec(NDRBG); puts_(" cases, "); putdec(bad); puts_(bad ? " WRONG\n" : " wrong\n");

    // throughput
    static const uint8_t key[32] = {1}, iv[12] = {2};
    uint32_t t0 = cycles();
    aes_gcm(1, key, iv, 12, 0, 0, big, 1024, buf, tag, 16);
    uint32_t t1 = cycles();
    drbg_generate(&d, big, 1024, 0, 0);
    uint32_t t2 = cycles();
    puts_("AES-256-GCM of 1024 bytes: "); putdec(t1 - t0); puts_(" cycles; CTR_DRBG 1024 bytes: ");
    putdec(t2 - t1); puts_(" cycles\n");

    // the word path (aligned buffers) against the byte path (unaligned), then decryption in place
    {
        static uint8_t a[1024 + 4] __attribute__((aligned(4))), u[1024 + 4], tag2[16];
        for (int i = 0; i < 1000; i++) a[i] = big[i];
        aes_gcm(1, key, iv, 12, big, 20, a, 1000, a, tag, 16);              // aligned, in place
        for (int i = 0; i < 1000; i++) u[i + 1] = big[i];
        aes_gcm(1, key, iv, 12, big, 20, u + 1, 1000, u + 1, tag2, 16);     // unaligned
        int ok = same(a, u + 1, 1000) && same(tag, tag2, 16);
        ok &= aes_gcm(0, key, iv, 12, big, 20, a, 1000, a, tag, 16) == 0 && same(a, big, 1000);
        tag[0] ^= 1;
        ok &= aes_gcm(0, key, iv, 12, big, 20, u + 1, 1000, u + 1, tag, 16) != 0;
        fails += !ok;
        puts_(ok ? "GCM word path = byte path, in-place decryption, modified tag rejected\n" : "GCM paths WRONG\n");
    }

    puts_(fails ? "RESULT: FAIL\n" : "RESULT: PASS\n");
    return fails;
}
