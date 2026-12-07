// Register addresses of the ML-DSA and ML-KEM accelerators (mldsa_accel.sv), same on the simulation and the board SoC.
#pragma once
#include <stdint.h>

// PicoRV32 SoCs: accelerators at 0x0400_0000, console / exit at 0x1000_0000.
// VexRiscv SoC (soc_vex.sv, build with -DCPU_VEX): the same addresses with bit 31 set (uncached IO),
// plus a cycle counter register, because the cycle CSR reads as 0 in that core variant.
#ifdef CPU_VEX
#define IO_BIT       0x80000000u
#define CPU_NAME     "VexRiscv"
#else
#define IO_BIT       0u
#define CPU_NAME     "PicoRV32"
#endif
#define MLDSA_BASE   (0x04000000u | IO_BIT)
#define CON_ADDR     (0x10000000u | IO_BIT)
#define CYCLE_ADDR   (0x10000020u | IO_BIT)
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
#define KPOLY_CTRL   (MLDSA_BASE + 0x300000u)
#define KPOLY_SEL    (MLDSA_BASE + 0x300004u)
#define KSMP_CTRL    (MLDSA_BASE + 0x300008u)
#define KPOLY_COEF   ((volatile uint32_t *)(MLDSA_BASE + 0x301000u))

static inline uint32_t cycles(void)
{
#ifdef CPU_VEX
    return REG(CYCLE_ADDR);
#else
    uint32_t c;
    __asm__ volatile ("rdcycle %0" : "=r"(c));
    return c;
#endif
}
