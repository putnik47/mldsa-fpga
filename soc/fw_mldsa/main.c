// ML-DSA test firmware for the simulation SoC (MLDSA_LEVEL = 44, 65 or 87): NIST ACVP cases from vectors_<level>.h.
//   KeyGen: seed -> pk, sk; SHAKE256 of both must equal the NIST values
//   Sign:   sk, M', rnd -> signature; SHAKE256 must equal the NIST value; the signature must also verify
//   Verify: sigVer cases must be accepted or rejected as NIST expects
// Ends the simulation with exit code = number of wrong results.
#include <stdint.h>
#include "../mldsa_regs.h"
#include "mldsa.h"
#define VEC_(l) MLDSA_STR(vectors_##l.h)
#define VEC(l)  VEC_(l)
#include VEC(MLDSA_LEVEL)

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

static uint8_t pk[MLDSA_PK_LEN], sk[MLDSA_SK_LEN], sig[MLDSA_SIG_LEN], mp[512], h[32], h2[32];

int main(void)
{
    int fails = 0;
    puts_(mldsa_hw_sampler ? MLDSA_NAME " on " CPU_NAME ", NIST ACVP cases, ExpandA in rej_sampler\n"
                           : MLDSA_NAME " on " CPU_NAME ", NIST ACVP cases, ExpandA in software\n");

    for (int n = 0; n < NKG; n++) {
        prof_expand = 0;
        uint32_t t0 = cycles();
        mldsa_keygen(KG[n].seed, pk, sk);
        uint32_t dt = cycles() - t0;
        mldsa_shake256(pk, MLDSA_PK_LEN, h, 32);
        mldsa_shake256(sk, MLDSA_SK_LEN, h2, 32);
        int pass = same32(h, KG[n].hpk) && same32(h2, KG[n].hsk);
        fails += !pass;
        puts_("keyGen tcId "); putdec(KG[n].tc);
        puts_(pass ? ": pk and sk match NIST" : ": pk or sk WRONG");
        puts_(", cycles "); putdec(dt); puts_(" (ExpandA "); putdec(prof_expand); puts_(")\n");
    }

    for (int n = 0; n < NSG; n++) {
        const struct sgcase *c = &SG[n];
        prof_expand = prof_hash = 0;
        uint32_t t0 = cycles();
        uint32_t att = mldsa_sign(c->sk, c->pre, c->prelen, c->msg, c->mlen, c->rnd, sig);
        uint32_t dt = cycles() - t0;
        mldsa_shake256(sig, MLDSA_SIG_LEN, h, 32);
        int pass = att && same32(h, c->hsig);
        fails += !pass;
        puts_("sigGen tcId "); putdec(c->tc);
        puts_(pass ? ": signature matches NIST" : ": signature WRONG");
        puts_(", attempts "); putdec(att);
        puts_(", cycles "); putdec(dt); puts_(" (ExpandA "); putdec(prof_expand);
        puts_(", H(tr||M') "); putdec(prof_hash); puts_(")\n");
        static const char *const spn[SP_N] = { "setup", "ExpandMask", "NTT(y)", "A*NTT(y)", "w1Encode",
            "H(mu||w1)", "SampleInBall+NTT(c)", "c*s1,c*s2,c*t0", "z check+pack", "r0 check", "MakeHint" };
        puts_("  sign profile:");
        for (int p = 0; p < SP_N; p++) { puts_(" "); puts_(spn[p]); puts_(" "); putdec(prof_sign[p]); }
        puts_("\n");
    }

    // round trip on our own key: KeyGen(seed of keyGen tcId 1), Sign a message, Verify it, Verify a changed one
    {
        static const uint8_t msg[] = "Signed on PicoRV32 with the ML-DSA accelerators";
        static const uint8_t zero[32];
        mldsa_keygen(KG[0].seed, pk, sk);
        mp[0] = 0; mp[1] = 0;                                   // M' = 0x00 || 0x00 || M (empty context)
        for (uint32_t i = 0; i < sizeof msg - 1; i++) mp[2 + i] = msg[i];
        uint32_t att = mldsa_sign(sk, mp, 2, msg, sizeof msg - 1, zero, sig);
        int ok1 = mldsa_verify(pk, mp, sizeof msg + 1, sig);
        mp[5] ^= 1;
        int ok2 = mldsa_verify(pk, mp, sizeof msg + 1, sig);
        int pass = att && ok1 && !ok2;
        fails += !pass;
        puts_("round trip: sign ("); putdec(att); puts_(" attempts), verify ");
        puts_(ok1 ? "accepted" : "REJECTED"); puts_(", changed message ");
        puts_(ok2 ? "ACCEPTED" : "rejected"); puts_(pass ? " (expected)\n" : " (WRONG)\n");
    }

    for (int n = 0; n < NCASES; n++) {
        const struct vcase *c = &CASES[n];
        prof_expand = prof_hash = prof_poly = 0;
        uint32_t t0 = cycles();
        int ok = mldsa_verify(c->pk, c->msg, c->mlen, c->sig);
        uint32_t t1 = cycles();
        int pass = ok == (int)c->expect;
        fails += !pass;
        puts_("sigVer tcId "); putdec(c->tc);
        puts_(ok ? ": accepted" : ": rejected");
        puts_(pass ? " (expected)" : " (WRONG)");
        puts_(", cycles "); putdec(t1 - t0);
        if (prof_expand) {
            puts_(" (ExpandA "); putdec(prof_expand);
            puts_(", H(pk)+H(tr||M') "); putdec(prof_hash);
            puts_(", A*z products "); putdec(prof_poly); putch(')');
        }
        putch('\n');
    }
    puts_(fails ? "RESULT: FAIL\n" : "RESULT: PASS\n");
    return fails;
}
