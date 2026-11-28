// Register addresses of the ML-DSA accelerators (mldsa_accel.sv), same on the simulation and the board SoC.
#pragma once
#include <stdint.h>

#define MLDSA_BASE   0x04000000u
#define REG(a)       (*(volatile uint32_t *)(a))

#define POLY_CTRL    (MLDSA_BASE + 0x000000u)
#define POLY_SEL     (MLDSA_BASE + 0x000004u)
#define POLY_COEF    ((volatile uint32_t *)(MLDSA_BASE + 0x001000u))
#define SHAKE_CTRL   (MLDSA_BASE + 0x100000u)
#define SHAKE_IN_LO  (MLDSA_BASE + 0x100004u)
#define SHAKE_IN_HI  (MLDSA_BASE + 0x100008u)
#define SHAKE_PUSH   (MLDSA_BASE + 0x10000Cu)
#define SHAKE_STAT   (MLDSA_BASE + 0x100010u)
#define SHAKE_OUT_LO (MLDSA_BASE + 0x100014u)
#define SHAKE_OUT_HI (MLDSA_BASE + 0x100018u)
#define SHAKE_POP    (MLDSA_BASE + 0x10001Cu)
#define SAMPLER_CTRL (MLDSA_BASE + 0x200000u)

static inline uint32_t cycles(void)
{
    uint32_t c;
    __asm__ volatile ("rdcycle %0" : "=r"(c));
    return c;
}
