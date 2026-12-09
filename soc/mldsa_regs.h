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

// poly_arith: write op (bits 1:0: NTT, INTT, PWM, MAC), MAC first (bit 2), MAC last (bit 3), start (bit 8);
// read bit 0 busy, bit 1 done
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
#define KCBD_CTRL    (MLDSA_BASE + 0x300014u)
#define DMA_ADDR     (MLDSA_BASE + 0x30000Cu)
#define DMA_CTRL     (MLDSA_BASE + 0x300010u)
enum { DMA_MEM2SHAKE = 0, DMA_MEM2POLY = 1, DMA_POLY2MEM = 2, DMA_POLYADD = 3 };
#define DMA_RAM_B    (1u << 2)
#define DMA_LAST     (1u << 3)
#define DMA_DSA      (1u << 4)            // polynomial ops on poly_arith (ML-DSA) instead of kem_poly

// Start a DMA transfer (accel_dma.sv) and wait for it. addr: word-aligned, in RAM.
static inline void dma_run(const void *addr, uint32_t ctrl)
{
    REG(DMA_ADDR) = (uint32_t)addr;
    REG(DMA_CTRL) = ctrl;
    while (REG(DMA_CTRL) & 1) ;
}

// After the DMA has written memory the CPU reads, drop stale lines from the VexRiscv D-cache
// (write-through, so nothing is lost; custom instruction, as LiteX uses). PicoRV32 has no cache.
static inline void dcache_invalidate(void)
{
#ifdef CPU_VEX
    __asm volatile(".word 0x0000500F" ::: "memory");
#endif
}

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
