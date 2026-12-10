// SLH-DSA-SHAKE-256s Verify test firmware for the simulation SoC: NIST ACVP sigVer cases from vectors.h must be
// accepted or rejected as NIST expects. Ends the simulation with exit code = number of wrong results.
#include <stdint.h>
#include "../mldsa_regs.h"
#include "slhdsa.h"
#include "vectors.h"

static void putch(char c) { REG(CON_ADDR) = (uint8_t)c; }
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
    puts_(SLH_NAME " Verify on " CPU_NAME ", NIST ACVP sigVer cases\n");
    for (uint32_t n = 0; n < NV; n++) {
        uint32_t t0 = cycles();
        int ok = slh_verify_pre(V[n].pk, 0, 0, V[n].msg, V[n].mlen, V[n].sig);
        uint32_t dt = cycles() - t0;
        int pass = ok == (int)V[n].expect;
        fails += !pass;
        puts_("sigVer tcId "); putdec(V[n].tc);
        puts_(ok ? ": accepted" : ": rejected");
        puts_(pass ? " (expected), " : " (WRONG), ");
        puts_(V[n].why); puts_(", cycles "); putdec(dt);
        puts_(", SHAKE256 runs "); putdec(slh_hashes); putch('\n');
    }
    puts_(fails ? "RESULT: FAIL\n" : "RESULT: PASS\n");
    return fails;
}
