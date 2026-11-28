// ML-DSA-44 Verify on the simulation SoC: runs the NIST ACVP sigVer cases from vectors.h
// and ends the simulation with exit code = number of cases with the wrong result.
#include <stdint.h>
#include "../mldsa_regs.h"
#include "mldsa_verify.h"
#include "vectors.h"

#define CON 0x10000000u

// ---------------- console ----------------
static void putch(char c) { REG(CON) = (uint8_t)c; }
static void puts_(const char *s) { while (*s) putch(*s++); }
static void putdec(uint32_t v)
{
    char buf[11];
    int n = 0;
    do { buf[n++] = '0' + v % 10; v /= 10; } while (v);
    while (n) putch(buf[--n]);
}

int main(void)
{
    int fails = 0;
    puts_(mldsa_hw_sampler ? "ML-DSA-44 Verify on PicoRV32, NIST ACVP sigVer cases, ExpandA in rej_sampler\n"
                     : "ML-DSA-44 Verify on PicoRV32, NIST ACVP sigVer cases, ExpandA in software\n");
    for (int n = 0; n < NCASES; n++) {
        const struct vcase *c = &CASES[n];
        prof_expand = prof_hash = prof_poly = 0;
        uint32_t t0 = cycles();
        int ok = mldsa44_verify(c->pk, c->msg, c->mlen, c->sig);
        uint32_t t1 = cycles();
        int pass = ok == (int)c->expect;
        fails += !pass;
        puts_("tcId "); putdec(c->tc);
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
